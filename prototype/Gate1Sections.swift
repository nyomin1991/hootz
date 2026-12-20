import AVFoundation
import CoreMedia
import Foundation
import os
import SQLite3
import FoundationModels
import Speech
import SwiftUI
import UIKit
#if canImport(FluidAudio)
// U3 on-device speaker diarization (pinned in project.yml). Guarded so the
// direct-swiftc Gate 1-family builds, which have no SPM packages, still
// compile: there the diarizer is an honest no-op, never a fake label.
import FluidAudio
#endif

struct Gate1Sections: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var probe = SpeechProbe()
    @State private var showingHistory = false
    @State private var showingHistoryError = false
    @State private var historyError = ""
    #if targetEnvironment(simulator)
    @State private var didSeedSimulator = false
    #endif

    var body: some View {
        Section("Local meetings") {
            Button("Meeting history") { showingHistory = true }
                .disabled(!probe.storageReady || probe.busy || probe.recording)
            Button("Load synthetic meetings") { loadSyntheticMeetings() }
                .disabled(!probe.storageReady || probe.busy || probe.recording)
        }
        .sheet(isPresented: $showingHistory) {
            NavigationStack {
                MeetingHistoryView(
                    meetings: probe.meetings,
                    onRename: { id, title in updateHistory { try probe.renameMeeting(id, title: title) } },
                    onDelete: { id in updateHistory { try probe.deleteMeeting(id) } }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { showingHistory = false }
                    }
                }
            }
            .alert("Could not update meeting history", isPresented: $showingHistoryError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(historyError)
            }
        }
        .task {
            probe.restore()
            #if PERSONAL_BETA
            // First foreground launch: an interrupted start-selected Polyglot
            // recording resumes automatically, even across a relaunch.
            probe.resumeAutomaticTranscription()
            #endif
            #if targetEnvironment(simulator)
            if !didSeedSimulator, ProcessInfo.processInfo.arguments.contains("--hootz-seed-simulator") {
                didSeedSimulator = true
                loadSyntheticMeetings()
            }
            #endif
            await probe.checkAssets(install: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)) { _ in
            probe.stop(interrupted: true)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                #if PERSONAL_BETA
                probe.pauseAutomaticTranscription()
                #endif
                probe.stop(interrupted: true)
            } else if phase == .active {
                probe.restore()
                #if PERSONAL_BETA
                probe.resumeAutomaticTranscription()
                #endif
            }
        }
        Section("Speech assets") {
            ForEach(probe.assets, id: \.self) { Text($0) }
            Button("Check assets") { Task { await probe.checkAssets(install: false) } }
                .disabled(probe.busy || probe.recording)
            Button("Download English and Mandarin assets") {
                Task { await probe.checkAssets(install: true) }
            }
            .disabled(probe.busy || probe.recording)
        }
        Section("Offline speech comparison") {
            Text("Use synthetic speech for this pilot. Each completed recording saves a separate meeting on this device.")
            Text(probe.status)
            if probe.recording {
                Button("Stop recording") { probe.stop() }
            } else if !probe.storageReady {
                Button("Retry local storage") { probe.restore() }
                    .disabled(probe.busy)
            } else if probe.needsAudioCleanup {
                Button("Retry temporary audio cleanup") { probe.deleteAudio() }
                    .disabled(probe.busy)
            } else if probe.hasPendingRecording {
                Button("Transcribe both locales") { Task { await probe.transcribe() } }
                    .disabled(probe.busy)
                Button("Delete temporary audio", role: .destructive) { probe.deleteAudio() }
                    .disabled(probe.busy)
            } else {
                Button("Start recording") { Task { await probe.start() } }
                    .disabled(probe.busy)
            }
            if let latest = probe.meetings.first {
                Text("Latest saved meeting: \(latest.title)")
                ForEach(latest.passes) { pass in
                    VStack(alignment: .leading) {
                        Text("\(pass.locale) · \(pass.seconds, format: .number.precision(.fractionLength(1))) s")
                            .font(.headline)
                        Text(pass.text.isEmpty ? "(No final speech recognized)" : pass.text).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func updateHistory(_ update: () throws -> Void) {
        do {
            try update()
        } catch {
            historyError = error.localizedDescription
            showingHistoryError = true
        }
    }

    private func loadSyntheticMeetings() {
        do {
            try probe.loadSyntheticMeetings()
            showingHistory = true
        } catch {
            probe.status = "Could not load synthetic meetings: \(error.localizedDescription)"
        }
    }
}

/// C3 durable storage kind of a pending capture. `nil` on rows written by
/// earlier builds means the legacy single `sample.caf`; `.parts` means the
/// durable `CapturePartStore` 15-minute parts under the same persisted
/// capture-source identity. Kept optional/string-coded so older pending rows
/// decode exactly as before and keep the old recording/restore/transcribe
/// paths unchanged.
fileprivate enum CaptureStorageKind: String, Codable, Sendable {
    case caf
    case parts
}

private struct PendingRecording: Codable {
    let id: UUID
    let createdAt: Date
    var transcriptSaved = false
    /// Durable identity of the audio capture this pending row represents
    /// (C1). Assigned once when the row is created — derived
    /// deterministically from the row's existing session UUID — never
    /// regenerated while the row exists, and carried into the committed
    /// `MeetingRecord.captureSourceID` on every transcript commit path, so
    /// C2–C5 can address the same capture session across pending and
    /// completed states. Optional so pending rows from older builds decode
    /// unchanged; a legacy row missing it is backfilled once in
    /// `SpeechProbe.restore()` before any transcription work begins.
    var captureSourceID: UUID? = nil
    /// Durable identity of the transcription work (the job) for this
    /// pending row (C1), for C2–C5 queueing to reference. Assigned and
    /// persisted together with `captureSourceID` (a distinct typed
    /// identity derived from the same session UUID), so no duplicate work
    /// is ever created for one session and no restore reassigns it.
    var transcriptionWorkID: UUID? = nil
    var transcribedSampleCount: Int? = nil
    var recordedSampleCount: Int? = nil
    /// Stamped transcript lines from successfully decoded bounded windows
    /// (PERSONAL_BETA Polyglot live path). Optional so pre-existing rows keep
    /// decoding without it.
    var transcribedLines: [String]? = nil
    /// Engine chosen when the recording started, so retries stay immutable
    /// even if the user changes the setting mid-recording. Nil on rows from
    /// older builds, which keep the manual current-selection flow.
    var engine: SpeechEngineKind? = nil
    /// C3: durable storage kind stamped once when the session starts. Nil on
    /// older rows = legacy `sample.caf`; `.parts` = durable part directory
    /// under `captureSourceID`. This marker — never `sample.caf` presence —
    /// decides how a pending row is restored, transcribed and cleaned up.
    var captureStorage: CaptureStorageKind? = nil
    /// C3: explicit privacy-pause / interruption / route-change / timed-stop
    /// events for this capture, persisted when practical. Optional so older
    /// rows decode unchanged.
    var captureGaps: [CaptureGapEvent]? = nil
    /// Set after stopping and verifying the recorded parts. Absence on an
    /// unfinished session says nothing about why its final update is missing.
    var partCaptureFinished: Bool? = nil

    var usesPartStorage: Bool { captureStorage == .parts }

    /// True only when the capture itself recorded a failure (never inferred
    /// from an empty or short file). Automatic transcription refuses failed
    /// audio so it can never be consumed and cleaned up later; the pending
    /// row and its audio stay available for an explicit manual retry.
    var hasCaptureFailure: Bool {
        captureGaps?.contains { $0.kind == .failure } == true
    }
}

// MARK: - C5 first increment: durable transcription queue (envelope-carried)

/// Position inside one durable capture part: the 1-based part index plus the
/// sample offset within that part. Stored alongside the job's global sample
/// cursor so a future worker resumes mid-part without re-deriving anything
/// from file counts.
struct TranscriptionPartCursor: Codable, Equatable, Sendable {
    var partIndex: Int
    var sampleOffset: Int
}

/// Why a job last failed (or, for a parked failed capture, why it must never
/// be claimed automatically). `message` is the human-readable detail;
/// `retryable` decides `.awaitingRetry` vs terminal `.failed`.
struct TranscriptionJobFailure: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case captureFailed
        case audioMissing
        case fingerprintMismatch
        case engineUnavailable
        case transcriptionFailed
        case cancelled
        case other
    }

    var kind: Kind
    var message: String
    var at: Date
    var retryable: Bool
}

/// Enough to relocate a job's audio after relaunch — never a display name
/// and never a user-derived path. Capture parts are addressed by their
/// persisted capture-source identity (the parts directory name); imported
/// audio by its candidate ID + fixed staged file name inside
/// `AudioImportStore` staging, fingerprinted by SHA-256. `.sampleCaf` is
/// reserved for the legacy single-file migration slice; no job with that
/// locator is created in this increment and no `sample.caf` is moved.
struct TranscriptionAudioLocator: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case captureParts
        case importedAudio
        case sampleCaf
    }

    var kind: Kind
    var captureSourceID: UUID? = nil
    var importCandidateID: UUID? = nil
    var stagedFileName: String? = nil
    var format: AudioImportFormat? = nil
    var fingerprint: String? = nil
    var byteCount: Int64? = nil
    var partCount: Int? = nil
    var totalFrames: Int? = nil
    var durationSeconds: Double? = nil
}

/// Verified normalized audio derived from an import original: the scratch
/// capture source the scheduler transcribed from, with its exact part
/// count/frame totals. Persisted on the job only after
/// `AudioImportNormalizer` verifies the whole output; the job's `locator`
/// keeps the immutable original (candidate, staged file, fingerprint,
/// byte count) for C7 cleanup decisions. Optional so jobs written before
/// normalization existed decode unchanged (prepared == nil ⇒ normalize).
struct TranscriptionPreparedAudio: Codable, Equatable, Sendable {
    var captureSourceID: UUID
    var partCount: Int
    var totalFrames: Int
    var normalizedByteCount: Int64
    var sourceDecodedFrames: Int64
    var sourceSampleRate: Double
    var sourceChannels: Int
}

/// Durable follow-up work created when a transcript commits: generate the
/// first summary and (when the stored title is still the untouched date
/// label) an automatic title. Persisted in the library envelope in the same
/// transaction as the transcript, so termination, backgrounding, a missing
/// model or a model-size change cannot silently lose the work; the
/// foreground worker resumes it on the next activation. `attempts` and
/// `nextRetryAt` are persisted before each model call so a crash mid-attempt
/// is replayable without hammering the model.
struct PostTranscriptionWork: Codable, Equatable, Sendable, Identifiable {
    var id: UUID { meetingID }
    let meetingID: UUID
    var attempts: Int = 0
    var lastAttemptAt: Date? = nil
    var nextRetryAt: Date? = nil
    var createdAt: Date
    var updatedAt: Date
}

/// One durable unit of future transcription work, carried in the library
/// envelope (the same protected SQLite transaction as the pending row it
/// parks, so job + pending can never commit separately).
///
/// Identities are stable and never reassigned: `id` is the job, `sessionID`
/// the capture session (pending row ID) or import candidate ID, and
/// `sourceID` the capture source or the import manifest's source ID.
/// `engine` is frozen at job creation — a worker must use exactly it and
/// never fall back to the current setting. `sampleCursor` is the global
/// captured-frame cursor (0 for imported audio until the conversion slice
/// defines its frames); `partCursor` refines it per part for part captures.
struct TranscriptionJob: Codable, Equatable, Sendable, Identifiable {
    enum State: String, Codable, Sendable {
        /// Ready to claim.
        case queued
        /// Owned by one claim (`claimID` + lease); late results presenting
        /// any other claim are rejected.
        case claimed
        /// Transient failure; claimable again at/after `nextRetryAt`.
        case awaitingRetry
        /// Terminal failure (or a failed capture parked for manual retry);
        /// never claimed automatically. `retryTranscriptionJob` requeues.
        case failed
        case completed
        case cancelled
    }

    let id: UUID
    let sessionID: UUID
    let sourceID: UUID
    var occurrenceDate: Date
    var engine: SpeechEngineKind
    var state: State
    var locator: TranscriptionAudioLocator
    var sampleCursor: Int = 0
    var partCursor: TranscriptionPartCursor? = nil
    var totalSampleCount: Int? = nil
    var attemptCount: Int = 0
    var failure: TranscriptionJobFailure? = nil
    var claimID: UUID? = nil
    var claimedAt: Date? = nil
    var leaseExpiresAt: Date? = nil
    var nextRetryAt: Date? = nil
    var resultMeetingID: UUID? = nil
    /// Verified derived audio for import jobs (see
    /// `TranscriptionPreparedAudio`); nil until normalization succeeds.
    var prepared: TranscriptionPreparedAudio? = nil
    /// Polyglot transcript lines checkpointed per successful ≤25 s window,
    /// in order, each already carrying its global time stamp.
    var transcriptLines: [String]? = nil
    /// Apple pass fragments checkpointed per completed part (global
    /// timestamps via the part's start offset), in order.
    var transcriptPasses: [MeetingTranscriptPass]? = nil
    /// Capture events carried from the pending row at handoff (privacy,
    /// interruption, timed stop, failure, recovery), promoted onto the
    /// meeting record. Nil for imports.
    var captureGaps: [CaptureGapEvent]? = nil
    /// Accumulated processing seconds across checkpoints, for the promoted
    /// pass's duration. U5 also reads it as the denominator of the job's
    /// measured catch-up rate, so it is never reset or back-dated.
    var processingSeconds: Double? = nil
    /// U5: measured catch-up rate for this job — audio seconds transcribed per
    /// wall-clock second of active processing, taken from the most recent
    /// checkpointed unit (frames advanced ÷ the wall time that produced them).
    /// Written only when that sample is plausible (see
    /// `TranscriptionCatchUpEstimator`), so a nil here means "not measured",
    /// never "fast". Optional so jobs written before U5 decode unchanged.
    var measuredAudioSecondsPerProcessingSecond: Double? = nil
    var createdAt: Date
    var updatedAt: Date
    /// C7 per-job audio retention flag. Optional so jobs written before C7
    /// decode unchanged. An explicit `true` keeps the audio out of every
    /// automatic and explicit removal action; an explicit `false` records a
    /// deliberate opt-out. For a newly verified job (it carries
    /// `coverageVerifiedAt`), unset retention follows C7's default of
    /// removing temporary audio after the verified transcript commits; legacy
    /// completed jobs without the coverage marker are never auto-removed.
    /// See `SpeechProbe.shouldAutoRetainAudio(for:)`. The Settings "remove
    /// audio for completed transcriptions" action treats its own confirmation
    /// as consent and removes jobs whose flag is unset or false — never
    /// explicitly true.
    var retainAudio: Bool? = nil
    /// C7: stamped in the same envelope transaction once every verified-
    /// complete job's audio directories are gone (or were already absent),
    /// so the removal actions list each item at most once and stay
    /// idempotent. Set only for `.completed` jobs whose meeting commit is
    /// verified; never rewritten for other states.
    var audioRemovedAt: Date? = nil
    /// Set in the same transaction that promotes a transcript ONLY when the
    /// job's persisted cursor covered its entire known audio timeline (all
    /// frames transcribed) and a non-empty meeting transcript was committed.
    /// Automatic retirement of temporary audio requires this proof, so legacy
    /// completed jobs (nil) and partially covered results are never silently
    /// deleted. Explicit Settings removal remains available as before.
    var coverageVerifiedAt: Date? = nil
}

// MARK: - U5 all-day processing: measured catch-up estimate

/// One measured catch-up sample: captured audio actually covered
/// (`audioSeconds`) per wall-clock second of active processing
/// (`processingSeconds`). Both numbers come only from real checkpoints —
/// cursor advance and the wall time the worker spent producing it — never
/// from a device class, a benchmark table or a guess.
struct TranscriptionCatchUpRate: Equatable, Sendable {
    var audioSeconds: Double
    var processingSeconds: Double

    /// A denominator below this never yields a rate: one short window is not
    /// evidence for an eight-hour day.
    static let minimumProcessingSeconds: Double = 5
    /// Plausible band for *audio seconds per processing second* on phones:
    /// 20x slower than realtime at the floor, 500x faster at the ceiling.
    /// Outside it the sample is treated as unusable — a torn measurement, a
    /// suspended process, a resumed job whose denominator belongs to earlier
    /// work — so callers abstain instead of printing an absurd wait.
    static let plausibleRateRange: ClosedRange<Double> = 0.05...500

    var rate: Double? {
        guard processingSeconds >= Self.minimumProcessingSeconds,
              audioSeconds > 0 else { return nil }
        let value = audioSeconds / processingSeconds
        guard TranscriptionCatchUpRate.isPlausible(value) else { return nil }
        return value
    }

    static func isPlausible(_ value: Double) -> Bool {
        value.isFinite && plausibleRateRange.contains(value)
    }
}

/// Everything the queue view needs to state "how long until Hootz is caught
/// up" honestly. Every field is a sum of stored job fields; `nil` means the
/// data cannot support that number yet and the UI must say so rather than
/// invent one.
struct TranscriptionCatchUpCoverage: Equatable, Sendable {
    /// Queued + claimed + awaiting-retry jobs: exactly what the claim loop
    /// still owns. Failed, cancelled and completed jobs never count.
    var activeJobCount: Int
    /// Captured frames still to transcribe across jobs with a known total.
    var pendingFrameCount: Int
    var remainingAudioSeconds: Double
    /// Nil unless *every* active job with audio left has a trustworthy
    /// measured rate. A partial sum is never presented as the whole wait.
    var remainingProcessingSeconds: Double?
    /// Nil unless every active job reports a known total frame count, so the
    /// "captured X of Y" pair is either exact for the whole queue or absent.
    var capturedAudioSeconds: Double?
    var totalAudioSeconds: Double?
    /// Audio bytes still owned by the queue, from the cached C7 accounting
    /// snapshot. Nil when no snapshot has matched the jobs yet.
    var pendingBytes: Int64?

    var isCaughtUp: Bool {
        remainingProcessingSeconds == 0 && remainingAudioSeconds == 0
    }
}

/// U5 catch-up math, deliberately dependency-free and side-effect-free so it
/// can be reasoned about (and compile-checked) away from the UI. Every input
/// is a persisted job field; every output is either measured or `nil`.
enum TranscriptionCatchUpEstimator {
    /// Global capture frame rate, identical to the recorder and the cursors.
    static let sampleRate: Double = 16_000
    /// Ceiling for one job's displayed wait: 20x its remaining audio duration
    /// (the slowest plausible rate). A wild denominator is clamped here, not
    /// silently trusted, and never allowed to print an unbounded number.
    static let maximumWaitPerAudioSecond: Double = 20

    static func totalFrames(for job: TranscriptionJob) -> Int? {
        if let total = job.totalSampleCount, total > 0 { return total }
        if let total = job.prepared?.totalFrames, total > 0 { return total }
        return nil
    }

    /// The job's most recent measured unit rate. Preferred over the lifetime
    /// average because thermal throttling slows a long catch-up down and the
    /// estimate should follow the phone instead of averaging the slowdown away.
    static func measuredRate(_ job: TranscriptionJob) -> Double? {
        guard let recent = job.measuredAudioSecondsPerProcessingSecond,
              TranscriptionCatchUpRate.isPlausible(recent) else { return nil }
        return recent
    }

    /// Lifetime measured rate for one job: cursor ÷ accumulated processing
    /// seconds (both are written by the same checkpoints). This is the value
    /// that survives relaunch and is aggregated per engine as a fallback.
    static func lifetimeRate(_ job: TranscriptionJob) -> Double? {
        TranscriptionCatchUpRate(
            audioSeconds: Double(max(0, job.sampleCursor)) / sampleRate,
            processingSeconds: max(0, job.processingSeconds ?? 0)
        ).rate
    }

    /// Rate for the unit just checkpointed. Nil for a no-op unit, a
    /// sub-second sample, or an implausible one, so a bad sample never becomes
    /// the stored rate. Deliberately does not need the 5 s lifetime minimum:
    /// one real Polyglot window is a valid recent sample.
    static func unitRate(framesAdvanced: Int, processingSeconds: Double) -> Double? {
        guard framesAdvanced > 0, processingSeconds >= 1 else { return nil }
        let value = (Double(framesAdvanced) / sampleRate) / processingSeconds
        guard TranscriptionCatchUpRate.isPlausible(value) else { return nil }
        return value
    }

    /// The rate an estimate should use: the latest unit rate when it agrees
    /// with the job's lifetime measurement, else that stable lifetime rate,
    /// else a measured same-engine fallback. This follows a phone that really
    /// slows down without letting one hitchy window triple the wait.
    static func jobRate(_ job: TranscriptionJob, fallbackRate: Double? = nil) -> Double? {
        let lifetime = lifetimeRate(job)
        guard let recent = measuredRate(job) else {
            if let lifetime { return lifetime }
            guard let fallbackRate,
                  TranscriptionCatchUpRate.isPlausible(fallbackRate) else { return nil }
            return fallbackRate
        }
        guard let lifetime else { return recent }
        let ratio = recent / lifetime
        return (ratio >= 1.0 / 3.0 && ratio <= 3.0) ? recent : lifetime
    }

    /// Honest remaining processing time for one job, in wall-clock seconds.
    /// Returns nil — the caller must then say "estimating…" or stay silent —
    /// whenever the total, the remaining frames, or a trustworthy rate is
    /// missing. `fallbackRate` is another measured rate for the same engine
    /// (never a constant).
    static func remainingEstimate(
        for job: TranscriptionJob,
        fallbackRate: Double? = nil
    ) -> Double? {
        guard let total = totalFrames(for: job) else { return nil }
        let cursor = min(max(job.sampleCursor, 0), total)
        let remainingFrames = total - cursor
        guard remainingFrames > 0 else { return nil }
        guard let rate = jobRate(job, fallbackRate: fallbackRate) else { return nil }
        let remainingAudio = Double(remainingFrames) / sampleRate
        let wait = remainingAudio / rate
        guard wait.isFinite, wait > 0 else { return nil }
        return min(wait, remainingAudio * maximumWaitPerAudioSecond)
    }

    /// Queue-wide coverage for the one-line summary. Returns nil when nothing
    /// is queued (nothing to summarise). Individual numbers inside abstain
    /// independently, so a queue with one unmeasured job still reports its
    /// count and frames while the wait stays "estimating…".
    static func coverage(
        jobs: [TranscriptionJob],
        fallbackRates: [SpeechEngineKind: Double] = [:],
        pendingBytes: Int64? = nil
    ) -> TranscriptionCatchUpCoverage? {
        let active = jobs.filter {
            $0.state == .queued || $0.state == .claimed || $0.state == .awaitingRetry
        }
        guard !active.isEmpty else { return nil }
        var pendingFrames = 0
        var remainingAudio: Double = 0
        var capturedAudio: Double = 0
        var totalAudio: Double = 0
        var everyTotalKnown = true
        var everyWaitKnown = true
        var wait: Double = 0
        for job in active {
            guard let total = totalFrames(for: job) else {
                everyTotalKnown = false
                everyWaitKnown = false
                continue
            }
            let cursor = min(max(job.sampleCursor, 0), total)
            capturedAudio += Double(cursor) / sampleRate
            totalAudio += Double(total) / sampleRate
            let remaining = total - cursor
            pendingFrames += remaining
            guard remaining > 0 else { continue }
            remainingAudio += Double(remaining) / sampleRate
            if let estimate = remainingEstimate(for: job, fallbackRate: fallbackRates[job.engine]) {
                wait += estimate
            } else {
                everyWaitKnown = false
            }
        }
        let processing: Double?
        if remainingAudio > 0 {
            processing = everyWaitKnown ? wait : nil
        } else {
            processing = everyTotalKnown ? 0 : nil
        }
        return TranscriptionCatchUpCoverage(
            activeJobCount: active.count,
            pendingFrameCount: pendingFrames,
            remainingAudioSeconds: remainingAudio,
            remainingProcessingSeconds: processing,
            capturedAudioSeconds: everyTotalKnown ? capturedAudio : nil,
            totalAudioSeconds: everyTotalKnown ? totalAudio : nil,
            pendingBytes: pendingBytes
        )
    }
}

private struct MeetingStore: Codable {
    var meetings: [MeetingRecord] = []
    var pending: PendingRecording?
    var notes: [NoteRecord]?
    /// Stable unordered-pair keys for suggested links the user dismissed
    /// (Build 13), each "kind:uuid|kind:uuid" with the two tokens sorted.
    /// Optional so stores saved by earlier builds decode unchanged.
    var dismissedSuggestedRelationships: [String]? = nil
    /// C5 durable transcription queue (Build 16 first increment): adopted
    /// imports and parked part captures, in enqueue order. Optional so
    /// Build 15 whole-store snapshots and earlier v2 envelopes — which
    /// have no such key — decode unchanged as "no work queued yet".
    var transcriptionQueue: [TranscriptionJob]? = nil
    /// User's personal vocabulary and aliases (Gate 2, U2). Optional so
    /// stores and envelopes written before this field decode unchanged (nil ⇒
    /// no entries). Only search consults it: no transcript or note text is
    /// ever rewritten.
    var personalVocabulary: [VocabularyEntry]? = nil
    /// Reviewable memory facts (Build 23). Optional and additive: a store
    /// written by Build 22 or earlier has no such key, and `JSONDecoder`
    /// leaves an optional property at nil, so an existing library decodes
    /// unchanged as "no facts yet". Facts are a derived layer stored beside
    /// the meetings, never inside them: deleting a meeting removes or
    /// detaches the facts that cited it (see `deleteMeeting`), and a transcript
    /// correction invalidates the facts that quoted the changed line.
    var facts: [MemoryFact]? = nil
    /// Persisted daily recaps (Gate 3, M4), one per local day. Optional and
    /// additive: a store written by an earlier build has no such key and
    /// decodes unchanged as "no recaps yet". Recaps are a derived layer beside
    /// the meetings — they cite meeting IDs and segment IDs, never own content —
    /// so `refreshDayRecapsIfNeeded` can rebuild or drop one without touching a
    /// meeting. See `DayRecapPlanner` (DayRecap.swift).
    var recaps: [DayRecap]? = nil
    var recapMembershipIndex: DayRecapPlanner.MembershipIndex? = nil
    /// Persistent Ask chat sessions (Gate 4, R6). Optional and additive: a
    /// store written before this field decodes unchanged as "no chat history",
    /// and nil re-encodes with no key. Sessions are a derived layer beside the
    /// meetings: a turn cites meeting/segment IDs and the verbatim text it
    /// answered from, so deleting a source can mark the affected turns stale
    /// in the same write (`ChatHistory.markingDeletedSource`). See
    /// `ChatHistory.swift`.
    var chatSessions: [ChatSession]? = nil
    /// Durable post-transcription summary/title work, additive and optional.
    var postTranscriptionWork: [PostTranscriptionWork]? = nil
    /// Import candidates whose transcription job was explicitly deleted.
    /// Keeping a durable tombstone means a directory removal that failed
    /// (or a leftover committed manifest) can never be adopted back into a
    /// brand-new queued job on the next activation. Additive and optional.
    var retiredImportCandidateIDs: [UUID]? = nil
}

/// The non-meeting half of the store, kept in the schema-v2 SQLite
/// envelope row (Build 16). Field-for-field the same optional shape as
/// `MeetingStore` minus `meetings`, so v1/JSON payloads split without
/// losing data, and notes/pending/dismissals stay outside the per-meeting
/// rows as before. `meetingCount` records how many meeting rows the
/// envelope was committed with, so a read that finds fewer rows flags a
/// corrupted v2 library instead of silently accepting missing meetings.
private struct LibraryEnvelope: Codable {
    var pending: PendingRecording?
    var notes: [NoteRecord]?
    var dismissedSuggestedRelationships: [String]? = nil
    /// C5 transcription queue, envelope-carried so every queue mutation
    /// commits in the same protected SQLite transaction as the rest of the
    /// library. Optional: v2 envelopes written before C5 have no such key
    /// and decode unchanged (no work queued).
    var transcriptionQueue: [TranscriptionJob]? = nil
    /// Personal vocabulary and aliases (Gate 2, U2), envelope-carried for the
    /// same reason as the queue: it is user content that must commit with the
    /// library and survive the verified round trip. Optional, so envelopes
    /// written before this field decode unchanged.
    var personalVocabulary: [VocabularyEntry]? = nil
    /// Reviewable memory facts (Build 23), envelope-carried so a fact write
    /// commits in the same transaction as the rest of the library. Optional:
    /// an envelope written before this field has no such key and decodes
    /// unchanged with no facts. There is no schema-version bump — the row
    /// payloads are unchanged, only this small envelope gains an optional key.
    var facts: [MemoryFact]? = nil
    /// Persisted daily recaps (Gate 3, M4), envelope-carried so a recap rebuild
    /// commits in the same protected transaction as the rest of the library.
    /// Optional: an envelope written before this field has no such key and
    /// decodes unchanged with no recaps. No schema-version bump — the meeting
    /// row payloads are unchanged, only this small envelope gains an optional
    /// key.
    var recaps: [DayRecap]? = nil
    var recapMembershipIndex: DayRecapPlanner.MembershipIndex? = nil
    /// Persistent Ask chat sessions (Gate 4, R6), envelope-carried so a turn is
    /// committed and verified with the library it cites. Optional: an envelope
    /// written before this field decodes unchanged as "no chat history", and
    /// nil writes no key. No schema-version bump — meeting rows are unchanged.
    var chatSessions: [ChatSession]? = nil
    /// Durable post-transcription summary/title work (additive, optional).
    var postTranscriptionWork: [PostTranscriptionWork]? = nil
    /// Durable tombstones for deleted import jobs (additive, optional).
    var retiredImportCandidateIDs: [UUID]? = nil
    var meetingCount: Int = 0
}

// MARK: - Protected SQLite library backing (Build 15/16, C1 increment)

/// Narrow, file-private SQLite backing for the meeting library. Schema v2
/// (Build 16) stores each meeting as one row keyed by its existing stable
/// UUID, with the row payload being the complete encoded `MeetingRecord`
/// (passes, edits, actions, links, pins, folders). The rest of the store —
/// the pending recording, notes and dismissed relationship keys — stays in
/// one versioned envelope row, exactly the library shape v1 had minus the
/// meetings array. Normalized segment/source/job tables are deliberately
/// left for a later increment. The database lives in its own Application
/// Support subdirectory with complete file protection — inherited by the
/// SQLite rollback-journal and temp files — and the same backup exclusion
/// as the JSON store it replaces. The Build 15 `library_snapshot` table
/// and `meetings.json` are never rewritten or deleted: both stay in place
/// as pre-migration safety copies.
///
/// Authority rules:
/// - A committed v2 envelope row is authoritative. If it or any meeting
///   row cannot be opened, read, or decoded, that is a surfaced failure —
///   never a silent fallback to the older snapshot or JSON copy.
/// - No envelope row (and no v1 snapshot row) means the original
///   migration can (re)run; a migration interrupted before commit is
///   retryable and leaves the v1/JSON source untouched.
/// - v2 only becomes authoritative inside one transaction that writes the
///   envelope row and every meeting row as a unit, after the exact
///   encoded bytes of all of them have been read back and matched, before
///   the commit.
fileprivate enum LibraryDatabase {
    /// Library schema version. 2 = envelope row + per-meeting rows.
    static let schemaVersion = 2

    private static var directory: URL { URL.applicationSupportDirectory.appending(path: "HootzLibrary") }
    private static var databaseURL: URL { directory.appending(path: "library.sqlite3") }

    /// C7 storage accounting: the directory holding the committed library
    /// database — the main file plus SQLite's sidecar files. Accounting
    /// reads file attributes only; the database is never opened or read
    /// for a size check.
    static var accountingDirectoryURL: URL { directory }
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct LibraryDatabaseError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// One meeting row: its stable UUID and its encoded `MeetingRecord`.
    struct StoredMeeting {
        let id: UUID
        let payload: Data
    }

    /// A committed v2 library: the envelope payload plus every meeting row
    /// in stored order (position ascending, matching the v1 array order).
    struct Library {
        let envelopePayload: Data
        let meetings: [StoredMeeting]
    }

    /// What the database currently commits. `.v1Snapshot` carries the Build
    /// 15 whole-store blob so the caller can migrate it; `.none` means no
    /// committed library exists and the original migration may (re)run.
    enum CommittedState {
        case v2(Library)
        case v1Snapshot(Data)
        case none
    }

    /// Returns the committed library state. Throws when a database exists
    /// but cannot be opened or read, or when a committed row uses an
    /// unknown schema version.
    static func committedState() throws -> CommittedState {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: databaseURL.path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return .none
        }
        var db: OpaquePointer?
        // A hot rollback journal after termination needs write access for
        // SQLite to recover the last committed state.
        let openResult = sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil)
        guard openResult == SQLITE_OK, let database = db else {
            let message = openResult == SQLITE_OK ? "The library database pointer was invalid."
                : String(cString: sqlite3_errstr(openResult))
            sqlite3_close(db)
            throw LibraryDatabaseError(message: "The meeting library could not be opened: \(message)")
        }
        defer { sqlite3_close(database) }
        let version = try readSchemaVersion(database)
        if version == schemaVersion {
            // An envelope row only exists after a fully committed v2 write,
            // so whenever it is present it is authoritative.
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(
                database,
                "SELECT schema_version, payload FROM library_envelope WHERE id = 1",
                -1, &statement, nil
            ) == SQLITE_OK else {
                throw LibraryDatabaseError(message: "The committed meeting library could not be read: \(errorMessage(database))")
            }
            defer { sqlite3_finalize(statement) }
            let stepResult = sqlite3_step(statement)
            guard stepResult == SQLITE_ROW else {
                throw LibraryDatabaseError(message: "The committed meeting library could not be read: \(errorMessage(database))")
            }
            let storedVersion = sqlite3_column_int64(statement, 0)
            guard storedVersion == schemaVersion else {
                throw LibraryDatabaseError(message: "The stored meeting library uses unknown version \(storedVersion).")
            }
            let envelopeByteCount = Int(sqlite3_column_bytes(statement, 1))
            guard let envelopeBlob = sqlite3_column_blob(statement, 1), envelopeByteCount > 0 else {
                throw LibraryDatabaseError(message: "The stored meeting library envelope is empty.")
            }
            // A committed envelope row always comes with the meeting rows
            // table (same transaction); anything else is corruption.
            return .v2(Library(envelopePayload: Data(bytes: envelopeBlob, count: envelopeByteCount), meetings: try storedMeetings(database)))
        }
        guard version == 0 else {
            throw LibraryDatabaseError(message: "The stored meeting library uses unknown version \(version).")
        }
        // No v2 tables: the Build 15 snapshot row decides, exactly as it
        // did before this increment.
        guard try tableExists(database, "library_snapshot") else { return .none }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "SELECT schema_version, payload FROM library_snapshot WHERE id = 1",
            -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The committed meeting library could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        let stepResult = sqlite3_step(statement)
        guard stepResult == SQLITE_ROW else {
            if stepResult == SQLITE_DONE { return .none }
            throw LibraryDatabaseError(message: "The committed meeting library could not be read: \(errorMessage(database))")
        }
        let storedVersion = sqlite3_column_int64(statement, 0)
        guard storedVersion == 1 else {
            throw LibraryDatabaseError(message: "The stored meeting library uses unknown version \(storedVersion).")
        }
        let byteCount = Int(sqlite3_column_bytes(statement, 1))
        guard let blob = sqlite3_column_blob(statement, 1), byteCount > 0 else {
            throw LibraryDatabaseError(message: "The stored meeting library snapshot is empty.")
        }
        return .v1Snapshot(Data(bytes: blob, count: byteCount))
    }

    /// Commits the envelope row and every meeting row as one unit, in a
    /// single transaction, with the exact written bytes of all of them
    /// verified by reading them back before commit. Used for the first
    /// migration write that makes v2 authoritative (and any future full
    /// rewrite); incremental checkpoints go through `applyDelta` instead.
    /// The stored row order (position) preserves the v1 array order. The
    /// Build 15 snapshot table and meetings.json are never touched here.
    /// The caller only treats the library as durable once this returns.
    static func saveLibrary(envelope: Data, meetings: [StoredMeeting]) throws {
        guard !envelope.isEmpty, envelope.count < Int(Int32.max) else {
            throw LibraryDatabaseError(message: "The meeting library envelope is empty or too large to store.")
        }
        guard Set(meetings.map(\.id)).count == meetings.count else {
            throw LibraryDatabaseError(message: "Refusing to store duplicate meeting IDs.")
        }
        for meeting in meetings {
            try validateRowPayload(meeting.payload)
        }
        let database = try openForWrite()
        defer { sqlite3_close(database) }
        try exec(database, "BEGIN IMMEDIATE;")
        var committed = false
        defer {
            if !committed { _ = try? exec(database, "ROLLBACK;") }
        }
        try createTables(database)
        try exec(database, "DELETE FROM meetings;")
        try writeEnvelopeRow(database, payload: envelope)
        var insert: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT INTO meetings (uuid, position, payload, updated_at) VALUES (?, ?, ?, ?);",
            -1, &insert, nil
        ) == SQLITE_OK, let insert else {
            throw LibraryDatabaseError(message: "The meeting library write could not be prepared: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(insert) }
        for (index, meeting) in meetings.enumerated() {
            try bindAndStepRow(insert, database: database, id: meeting.id, position: index, payload: meeting.payload)
        }
        // Verify the exact bytes of the envelope and every row are readable
        // before the commit that makes this library authoritative.
        try verifyWrittenRows(database, envelope: envelope, meetings: meetings)
        try exec(database, "PRAGMA user_version = \(schemaVersion);")
        try exec(database, "COMMIT;")
        committed = true
    }

    /// A bounded change to an already-committed v2 library: the new
    /// envelope payload plus only the meeting rows that actually changed
    /// (inserted, payload-updated, or repositioned) and the rows to
    /// delete. `expectedEnvelope`, `expectedOrder`, and the committed
    /// payloads in `expected` describe the library this delta was computed
    /// against and are verified inside the write transaction before
    /// anything is applied, so a concurrent or stale writer is surfaced as
    /// a failure instead of being silently overwritten.
    struct LibraryDelta {
        let envelope: Data
        let expectedEnvelope: Data
        /// Committed row order (uuid, position ascending).
        let expectedOrder: [UUID]
        /// Full final row order, verified after the writes.
        let targetOrder: [UUID]
        /// Committed payloads of the existing rows `rowsToWrite` replaces.
        let expected: [StoredMeeting]
        /// Every row to (re)write, each with its final dense position.
        let rowsToWrite: [RowWrite]
        let deletedIDs: [UUID]
    }

    /// One meeting-row write with its final position.
    struct RowWrite {
        let id: UUID
        let position: Int
        let payload: Data
    }

    /// Applies a bounded delta to the committed v2 library as one atomic
    /// transaction: removed rows are deleted, changed rows updated, new
    /// rows inserted, and the new envelope written in the same unit.
    /// Position changes are handled by first parking every rewritten
    /// existing row at a unique negative temporary position, so no
    /// intermediate state violates the unique position constraint; a
    /// pending-recording checkpoint with no meeting changes writes only
    /// the small envelope row. The committed bytes this delta was computed
    /// against are verified before any change is applied, and the written
    /// bytes, final order, and every rewritten row are verified by reading
    /// them back before the commit. `PRAGMA user_version` is only
    /// re-affirmed here; the first migration remains the only writer that
    /// switches authority to v2.
    static func applyDelta(_ delta: LibraryDelta) throws {
        guard !delta.envelope.isEmpty, delta.envelope.count < Int(Int32.max) else {
            throw LibraryDatabaseError(message: "The meeting library envelope is empty or too large to store.")
        }
        guard Set(delta.expectedOrder).count == delta.expectedOrder.count,
              Set(delta.targetOrder).count == delta.targetOrder.count else {
            throw LibraryDatabaseError(message: "Refusing to store duplicate meeting IDs.")
        }
        let writtenIDs = Set(delta.rowsToWrite.map(\.id))
        guard writtenIDs.count == delta.rowsToWrite.count,
              writtenIDs.isDisjoint(with: delta.deletedIDs) else {
            throw LibraryDatabaseError(message: "Refusing to store duplicate meeting IDs.")
        }
        for row in delta.rowsToWrite {
            try validateRowPayload(row.payload)
        }
        let database = try openForWrite()
        defer { sqlite3_close(database) }
        try exec(database, "BEGIN IMMEDIATE;")
        var committed = false
        defer {
            if !committed { _ = try? exec(database, "ROLLBACK;") }
        }
        try createTables(database)
        // Stale-writer guard: the committed library must still be exactly
        // the one this delta was computed against, or the write fails and
        // rolls back instead of discarding someone else's commit.
        try verifyEnvelopePayload(database, equals: delta.expectedEnvelope, failure: "The committed meeting library changed outside this writer.")
        try verifyRowOrder(database, equals: delta.expectedOrder)
        try verifyCommittedRowPayloads(database, expected: delta.expected)
        // Write the new envelope row in the same transaction. The bounded
        // path still owns the whole library state (pending recording, notes,
        // dismissals, meetingCount), so the envelope must be persisted here
        // exactly like `saveLibrary` does — otherwise a recording start/stop
        // or a meeting add/delete changes the envelope in memory but the
        // read-back below sees the stale row and fails.
        try writeEnvelopeRow(database, payload: delta.envelope)
        var delete: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "DELETE FROM meetings WHERE uuid = ?;", -1, &delete, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library write could not be prepared: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(delete) }
        for id in delta.deletedIDs {
            guard sqlite3_bind_text(delete, 1, id.uuidString, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_step(delete) == SQLITE_DONE else {
                throw LibraryDatabaseError(message: "The meeting library row could not be deleted: \(errorMessage(database))")
            }
            sqlite3_reset(delete)
        }
        var park: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "UPDATE meetings SET position = ? WHERE uuid = ?;", -1, &park, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library write could not be prepared: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(park) }
        var upsert: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT OR REPLACE INTO meetings (uuid, position, payload, updated_at) VALUES (?, ?, ?, ?);",
            -1, &upsert, nil
        ) == SQLITE_OK, let upsert else {
            throw LibraryDatabaseError(message: "The meeting library write could not be prepared: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(upsert) }
        let existing = Set(delta.expectedOrder)
        // Park every rewritten existing row at a unique negative temporary
        // position first, so a later final position never collides with a
        // slot another row has not left yet.
        for row in delta.rowsToWrite where existing.contains(row.id) {
            guard sqlite3_bind_int64(park, 1, Int64(-row.position - 1)) == SQLITE_OK,
                  sqlite3_bind_text(park, 2, row.id.uuidString, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_step(park) == SQLITE_DONE else {
                throw LibraryDatabaseError(message: "The meeting library row could not be repositioned: \(errorMessage(database))")
            }
            sqlite3_reset(park)
        }
        for row in delta.rowsToWrite {
            guard row.position >= 0, row.position < delta.targetOrder.count else {
                throw LibraryDatabaseError(message: "The meeting library row position is invalid.")
            }
            try bindAndStepRow(upsert, database: database, id: row.id, position: row.position, payload: row.payload)
        }
        // Verify the exact bytes of the envelope, the final row order, and
        // every rewritten row are readable before the commit.
        try verifyEnvelopePayload(database, equals: delta.envelope, failure: "The stored meeting library envelope did not match after write.")
        try verifyRowOrder(database, equals: delta.targetOrder)
        try verifyDeltaWrittenRows(database, delta: delta)
        try exec(database, "PRAGMA user_version = \(schemaVersion);")
        try exec(database, "COMMIT;")
        committed = true
    }

    /// Opens the library database for a write transaction: ensures the
    /// protected directory exists, opens read-write (creating the file as
    /// needed), applies file protection before any transaction, and sets
    /// the durability pragmas. The caller owns the transaction and the
    /// close.
    private static func openForWrite() throws -> OpaquePointer {
        try prepareDirectory()
        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(
            databaseURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil
        )
        guard openResult == SQLITE_OK, let database = db else {
            let message = openResult == SQLITE_OK ? "The library database pointer was invalid."
                : String(cString: sqlite3_errstr(openResult))
            sqlite3_close(db)
            throw LibraryDatabaseError(message: "The meeting library could not be opened: \(message)")
        }
        do {
            // Apply protection before the transaction, so a protection
            // error cannot be reported after the new library state has
            // committed.
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete], ofItemAtPath: databaseURL.path
            )
            // The rollback journal inherits protection from the library
            // directory. Keep SQLite's other temporary data in memory.
            try exec(database, "PRAGMA journal_mode = DELETE;")
            try exec(database, "PRAGMA synchronous = FULL;")
            try exec(database, "PRAGMA temp_store = MEMORY;")
        } catch {
            sqlite3_close(database)
            throw error
        }
        return database
    }

    private static func createTables(_ database: OpaquePointer) throws {
        try exec(
            database,
            """
            CREATE TABLE IF NOT EXISTS library_envelope (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                schema_version INTEGER NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            """
        )
        try exec(
            database,
            """
            CREATE TABLE IF NOT EXISTS meetings (
                uuid TEXT PRIMARY KEY,
                position INTEGER NOT NULL UNIQUE,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            """
        )
    }

    private static func writeEnvelopeRow(_ database: OpaquePointer, payload: Data) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            "INSERT OR REPLACE INTO library_envelope (id, schema_version, payload, updated_at) VALUES (1, ?, ?, ?);",
            -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library write could not be prepared: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        let blobResult = payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            sqlite3_bind_blob(statement, 2, raw.baseAddress, Int32(payload.count), sqliteTransient)
        }
        guard sqlite3_bind_int64(statement, 1, Int64(schemaVersion)) == SQLITE_OK,
              blobResult == SQLITE_OK,
              sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library envelope could not be bound: \(errorMessage(database))")
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw LibraryDatabaseError(message: "The meeting library envelope could not be written: \(errorMessage(database))")
        }
    }

    /// Binds and steps one meeting-row insert/upsert statement (uuid,
    /// position, payload, updated_at), resetting it for the next row.
    private static func bindAndStepRow(
        _ statement: OpaquePointer, database: OpaquePointer, id: UUID, position: Int, payload: Data
    ) throws {
        let blobResult = payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            sqlite3_bind_blob(statement, 3, raw.baseAddress, Int32(payload.count), sqliteTransient)
        }
        guard sqlite3_bind_text(statement, 1, id.uuidString, -1, sqliteTransient) == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, Int64(position)) == SQLITE_OK,
              blobResult == SQLITE_OK,
              sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library row could not be bound: \(errorMessage(database))")
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw LibraryDatabaseError(message: "The meeting library row could not be written: \(errorMessage(database))")
        }
        sqlite3_reset(statement)
    }

    private static func validateRowPayload(_ payload: Data) throws {
        guard !payload.isEmpty else {
            throw LibraryDatabaseError(message: "Refusing to store an empty meeting payload.")
        }
        guard payload.count < Int(Int32.max) else {
            throw LibraryDatabaseError(message: "The meeting library payload is too large to store.")
        }
    }

    /// Reads the committed envelope payload back and compares it
    /// byte-for-byte with `payload`.
    private static func verifyEnvelopePayload(
        _ database: OpaquePointer, equals payload: Data, failure: String
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT payload FROM library_envelope WHERE id = 1", -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library envelope could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw LibraryDatabaseError(message: failure)
        }
        let byteCount = Int(sqlite3_column_bytes(statement, 0))
        guard let blob = sqlite3_column_blob(statement, 0), byteCount > 0,
              Data(bytes: blob, count: byteCount) == payload else {
            throw LibraryDatabaseError(message: failure)
        }
    }

    /// Reads the committed row uuids in position order and compares them
    /// with `order` exactly, including the count.
    private static func verifyRowOrder(_ database: OpaquePointer, equals order: [UUID]) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT uuid FROM meetings ORDER BY position", -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The committed meeting rows could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        var index = 0
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            guard index < order.count, let uuidText = sqlite3_column_text(statement, 0),
                  String(cString: uuidText) == order[index].uuidString else {
                throw LibraryDatabaseError(message: "The committed meeting rows changed outside this writer.")
            }
            index += 1
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE, index == order.count else {
            throw LibraryDatabaseError(message: "The committed meeting rows changed outside this writer.")
        }
    }

    /// Confirms the committed payload of each row about to be rewritten
    /// still matches the bytes this delta was computed against.
    private static func verifyCommittedRowPayloads(
        _ database: OpaquePointer, expected: [StoredMeeting]
    ) throws {
        guard !expected.isEmpty else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT payload FROM meetings WHERE uuid = ?", -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The committed meeting rows could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        for row in expected {
            guard sqlite3_bind_text(statement, 1, row.id.uuidString, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else {
                throw LibraryDatabaseError(message: "The committed meeting rows changed outside this writer.")
            }
            let byteCount = Int(sqlite3_column_bytes(statement, 0))
            guard let blob = sqlite3_column_blob(statement, 0), byteCount > 0,
                  Data(bytes: blob, count: byteCount) == row.payload else {
                throw LibraryDatabaseError(message: "The committed meeting rows changed outside this writer.")
            }
            sqlite3_reset(statement)
        }
    }

    /// Reads every row written by a delta back inside the open transaction
    /// and compares its stored bytes and position with what was written.
    private static func verifyDeltaWrittenRows(
        _ database: OpaquePointer, delta: LibraryDelta
    ) throws {
        guard !delta.rowsToWrite.isEmpty else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT position, payload FROM meetings WHERE uuid = ?", -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The written meeting rows could not be read back: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        for row in delta.rowsToWrite {
            guard sqlite3_bind_text(statement, 1, row.id.uuidString, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else {
                throw LibraryDatabaseError(message: "The stored meeting rows did not match after write.")
            }
            let position = sqlite3_column_int64(statement, 0)
            let byteCount = Int(sqlite3_column_bytes(statement, 1))
            guard let blob = sqlite3_column_blob(statement, 1), byteCount > 0,
                  position == Int64(row.position),
                  Data(bytes: blob, count: byteCount) == row.payload else {
                throw LibraryDatabaseError(message: "The stored meeting rows did not match after write.")
            }
            sqlite3_reset(statement)
        }
    }

    /// Reads the committed meeting rows in stored (position) order. Throws
    /// on a missing or malformed row so a partial v2 library is surfaced,
    /// never silently accepted.
    private static func storedMeetings(_ database: OpaquePointer) throws -> [StoredMeeting] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT uuid, payload FROM meetings ORDER BY position", -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The committed meeting rows could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        var meetings: [StoredMeeting] = []
        var stepResult = sqlite3_step(statement)
        while stepResult == SQLITE_ROW {
            guard let uuidText = sqlite3_column_text(statement, 0) else {
                throw LibraryDatabaseError(message: "A stored meeting row has no stable ID.")
            }
            guard let id = UUID(uuidString: String(cString: uuidText)) else {
                throw LibraryDatabaseError(message: "A stored meeting row has an invalid stable ID.")
            }
            let byteCount = Int(sqlite3_column_bytes(statement, 1))
            guard let blob = sqlite3_column_blob(statement, 1), byteCount > 0 else {
                throw LibraryDatabaseError(message: "A stored meeting row payload is empty.")
            }
            meetings.append(StoredMeeting(id: id, payload: Data(bytes: blob, count: byteCount)))
            stepResult = sqlite3_step(statement)
        }
        guard stepResult == SQLITE_DONE else {
            throw LibraryDatabaseError(message: "The committed meeting rows could not be read: \(errorMessage(database))")
        }
        return meetings
    }

    /// Reads the envelope and every row back inside the open transaction
    /// and compares them byte-for-byte with what was written, including
    /// the stored order.
    private static func verifyWrittenRows(
        _ database: OpaquePointer, envelope: Data, meetings: [StoredMeeting]
    ) throws {
        var envelopeStatement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT payload FROM library_envelope WHERE id = 1", -1, &envelopeStatement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The written library envelope could not be read back: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(envelopeStatement) }
        guard sqlite3_step(envelopeStatement) == SQLITE_ROW else {
            throw LibraryDatabaseError(message: "The written library envelope was not readable after write.")
        }
        let envelopeByteCount = Int(sqlite3_column_bytes(envelopeStatement, 0))
        guard let envelopeBlob = sqlite3_column_blob(envelopeStatement, 0), envelopeByteCount > 0,
              Data(bytes: envelopeBlob, count: envelopeByteCount) == envelope else {
            throw LibraryDatabaseError(message: "The stored meeting library envelope did not match after write.")
        }
        var rows: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT uuid, position, payload FROM meetings ORDER BY position", -1, &rows, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The written meeting rows could not be read back: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(rows) }
        var index = 0
        var result = sqlite3_step(rows)
        while result == SQLITE_ROW {
            guard index < meetings.count else {
                throw LibraryDatabaseError(message: "The stored meeting rows did not match after write.")
            }
            guard let uuidText = sqlite3_column_text(rows, 0) else {
                throw LibraryDatabaseError(message: "The written meeting row lost its stable ID.")
            }
            let position = sqlite3_column_int64(rows, 1)
            let byteCount = Int(sqlite3_column_bytes(rows, 2))
            guard let blob = sqlite3_column_blob(rows, 2), byteCount > 0,
                  String(cString: uuidText) == meetings[index].id.uuidString,
                  position == Int64(index),
                  Data(bytes: blob, count: byteCount) == meetings[index].payload else {
                throw LibraryDatabaseError(message: "The stored meeting rows did not match after write.")
            }
            index += 1
            result = sqlite3_step(rows)
        }
        guard result == SQLITE_DONE, index == meetings.count else {
            throw LibraryDatabaseError(message: "The stored meeting rows did not match after write.")
        }
    }

    /// Creates the library subdirectory with the same protection posture as
    /// the JSON store: complete file protection (inherited by files SQLite
    /// creates inside it) and exclusion from backups.
    private static func prepareDirectory() throws {
        let manager = FileManager.default
        var directory = Self.directory
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var settings = URLResourceValues()
        settings.isExcludedFromBackup = true
        try directory.setResourceValues(settings)
        try manager.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path
        )
    }

    private static func exec(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The meeting library statement failed: \(errorMessage(database))")
        }
    }

    private static func readSchemaVersion(_ database: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The library schema version could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw LibraryDatabaseError(message: "The library schema version could not be read: \(errorMessage(database))")
        }
        return Int(sqlite3_column_int(statement, 0))
    }

    private static func tableExists(_ database: OpaquePointer, _ name: String) throws -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", -1, &statement, nil
        ) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The library schema could not be read: \(errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, name, -1, sqliteTransient) == SQLITE_OK else {
            throw LibraryDatabaseError(message: "The library schema query could not be bound: \(errorMessage(database))")
        }
        let result = sqlite3_step(statement)
        if result == SQLITE_ROW { return true }
        if result == SQLITE_DONE { return false }
        throw LibraryDatabaseError(message: "The library schema could not be read: \(errorMessage(database))")
    }

    private static func errorMessage(_ database: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(database))
    }
}

@MainActor
@Observable
final class SpeechProbe {
    /// Sample rate used by the recorder and by slice bookkeeping.
    static let audioSampleRate: Double = 16_000
    /// Each transcription slice covers 15 minutes of audio.
    static let transcriptionSliceSeconds: Double = 900
    static let transcriptionSliceSampleCount = Int(audioSampleRate * transcriptionSliceSeconds)

    private var activeLocales: [Locale] { appleLocales(for: SpeechEngineSettings.shared.engine) }

    private func appleLocales(for engine: SpeechEngineKind) -> [Locale] {
        switch engine {
        case .appleEnglish: [Locale(identifier: "en-US")]
        case .appleMandarin: [Locale(identifier: "zh-CN")]
        case .parakeetUltra, .polyglotLion: []
        }
    }
    private let directory = URL.applicationSupportDirectory.appending(path: "HootzSpeechProbe")
    private var audio: URL { directory.appending(path: "sample.caf") }
    private var history: URL { directory.appending(path: "meetings.json") }
    private var legacyResult: URL { directory.appending(path: "passes.json") }
    private var recorder: AVAudioRecorder?
    /// C3 parts capture for every engine in the personal builds. Exactly one
    /// of `recorder` / `partRecorder` is alive during a capture. Legacy
    /// pending rows (no storage marker) and non-personal builds keep the
    /// `sample.caf` path unchanged.
    private var partRecorder: PartAudioRecorder?
    /// Main-queue observers forwarded to the live part recorder. Removed when
    /// the capture ends so a finished recorder can never receive a stale
    /// callback.
    private var captureNotificationTokens: [NSObjectProtocol] = []
    /// Wall-clock start of the current privacy pause (session-only), used to
    /// persist the honest paused duration on resume.
    private var partPauseStartedAt: Date?
    #if PERSONAL_BETA
    private static let recordingLimitSecondsKey = "hootz.recordingLimitSeconds"
    /// C2: whether the optional auto-stop timer is armed. Absent (a fresh
    /// install, or a build that never wrote it) means OFF — no arbitrary
    /// stop by default. An older build's explicitly chosen recording limit
    /// (`recordingLimitSecondsKey` present) is honoured as an explicit
    /// selection, so the timer stays armed with those minutes.
    private static let recordingTimerEnabledKey = "hootz.recordingTimerEnabled"
    private static let defaultRecordingLimitMinutes = 60

    /// Delegate bridge for the active recorder, retained because the recorder
    /// holds its delegate weakly. Observes the timed record(forDuration:) stop.
    private var recorderEventBridge: RecorderEventBridge?
    /// Set when a stop happened while the app was inactive and the automatic
    /// transcription still needs the foreground retry. Session-only, so old
    /// uncommitted recordings keep the manual Build 4 retry.
    private var awaitingAutomaticTranscription = false

    #if canImport(MLXAudioSTT)
    private var checkpointTimer: Timer?
    private var polyglotTask: Task<Void, Never>?
    private var polyglotForeground = false
    private var liveDecodeRetryAfter = Date.distantPast
    private let polyglotLog = Logger(subsystem: "com.hootz.gate0probe", category: "polyglot-checkpoint")
    #endif
    #if canImport(FluidAudio)
    /// Parakeet Ultra (FluidAudio ASR) on-device live engine, parallel to the
    /// MLX/Polyglot path. Distinct task/fg/timer/log so both engines can stay
    /// selectable without sharing live-decoding state.
    private var parakeetCheckpointTimer: Timer?
    private var parakeetTask: Task<Void, Never>?
    private var parakeetForeground = false
    private var parakeetLiveDecodeRetryAfter = Date.distantPast
    private let parakeetLog = Logger(subsystem: "com.hootz.gate0probe", category: "parakeet-checkpoint")
    #endif
    private var recordingLimitMinutesBacking = SpeechProbe.storedRecordingLimitMinutes()
    private var recordingTimerEnabledBacking = SpeechProbe.storedRecordingTimerEnabled()

    private static func storedRecordingTimerEnabled() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: recordingTimerEnabledKey) != nil {
            return defaults.bool(forKey: recordingTimerEnabledKey)
        }
        // Migration: an older build's explicitly chosen limit counts as an
        // explicit timer selection, so it is preserved instead of silently
        // disarmed. The never-touched key (fresh install) stays OFF.
        return defaults.object(forKey: recordingLimitSecondsKey) != nil
    }

    private static func storedRecordingLimitMinutes() -> Int {
        let seconds = UserDefaults.standard.integer(forKey: recordingLimitSecondsKey)
        // Stored as whole seconds; absent or malformed values use the default.
        let minutes = seconds > 0 ? Int((Double(seconds) / 60).rounded()) : defaultRecordingLimitMinutes
        return min(max(minutes, 1), 120)
    }
    #endif
    private var store = MeetingStore()
    private(set) var searchLibraryRevision: UInt64 = 0
    @ObservationIgnored private var storeRevision: UInt64 = 0
    /// Bumped only when committed meeting rows actually change. Background
    /// recap work validates against this generation so a stale result can
    /// never overwrite a recap after an edit, delete or new transcript,
    /// while envelope-only writes (queue checkpoints, pending-audio cursor,
    /// facts, chat) do not needlessly invalidate it.
    @ObservationIgnored private var meetingsGeneration: UInt64 = 0
    @ObservationIgnored private var restoreRecapWork: Task<DayRecapPlanner.Refresh, Never>?
    @ObservationIgnored private var retryCancelledRestoreRecaps = false
    @ObservationIgnored private var completedRestoreRecapInput: RestoreRecapInput?
    /// Targeted off-main recap rebuild for text edits/delete/promotion: the
    /// affected days are invalidated in the source commit, then recomputed
    /// off-main and merged only if the meeting generation and preferences
    /// are still current. Unrelated days are never rebuilt or rewritten.
    @ObservationIgnored private var targetedRecapWork: Task<DayRecapPlanner.Refresh, Never>?
    @ObservationIgnored private var targetedRecapInputKeys: Set<String> = []
    @ObservationIgnored private var targetedRecapPendingKeys: Set<String> = []

    private struct TargetedRecapInput: Equatable {
        var dayKeys: Set<String>
        var meetingsGeneration: UInt64
        var calendar: Calendar
        var language: SummaryLanguagePreference
        var length: DayRecapLength
        var includeActionItems: Bool
    }

    private struct RestoreRecapInput: Equatable {
        var revision: UInt64
        var calendar: Calendar
        var language: SummaryLanguagePreference
        var length: DayRecapLength
        var includeActionItems: Bool
    }

    private struct KeyPointInput: Equatable {
        let passes: [MeetingTranscriptPass]
        let turns: [SpeakerTurn]?
        let names: [Int: String]?
        let selfSpeaker: Int?

        init(_ meeting: MeetingRecord) {
            passes = meeting.passes
            turns = meeting.speakerTurns
            names = meeting.speakerNames
            selfSpeaker = meeting.selfSpeakerOrdinal
        }
    }

    private struct EventScanInput: Equatable {
        let passes: [MeetingTranscriptPass]
        let referenceDate: Date
        let calendar: Calendar
    }

    private struct CompletedEventScan {
        let input: EventScanInput
        let scannedAt: Date
        let expiresAt: Date
    }

    @ObservationIgnored private var completedKeyPoints: [UUID: KeyPointInput] = [:]
    @ObservationIgnored private var completedEventScans: [UUID: CompletedEventScan] = [:]
    @ObservationIgnored private var activeKeyPointScans: [UUID: KeyPointInput] = [:]
    @ObservationIgnored private var activeEventScans: [UUID: EventScanInput] = [:]
    /// Encoding of the last committed v2 library (envelope payload plus
    /// per-meeting row payloads in committed order), so normal checkpoints
    /// persist a bounded delta — the new envelope plus only the meeting
    /// rows that actually changed — instead of rewriting every row. Nil
    /// until a v2 library has been read or committed.
    private var committedEnvelope: Data?
    private var committedMeetings: [LibraryDatabase.StoredMeeting]?

    var recording: Bool { recorder != nil || partRecorder != nil }
    /// A session can still own a recorder during a system interruption.
    /// Use the recorder's actual state for live microphone indicators.
    var isCapturingAudio: Bool {
        // Recorder transitions publish a status notice even if ownership is unchanged.
        _ = status
        if let partRecorder { return partRecorder.status.state == .running }
        return recorder?.isRecording == true
    }
    /// C2 pause-for-privacy state: the recorder (and the audio session) is
    /// still owned while paused, but no audio is captured and no live
    /// inference runs against the incomplete stream. Session-only: a
    /// terminated process recovers through the existing pending-audio path.
    private(set) var paused = false
    /// Set when the last Start was refused because microphone permission
    /// was denied, so the recorder card can offer the Settings route.
    private(set) var microphonePermissionDenied = false
    /// C2: elapsed captured audio in seconds, straight from the recorder.
    /// `AVAudioRecorder.currentTime` tracks written audio, so it freezes
    /// during a pause — the elapsed display therefore uses captured-time
    /// semantics, not wall-clock time. C3 part captures use the recorder's
    /// single captured-frame timeline, which has the same pause semantics.
    /// Nil when not recording.
    var captureElapsedSeconds: TimeInterval? {
        if let partRecorder { return partRecorder.status.capturedSeconds }
        return recorder?.currentTime
    }

    var recordingStartedAt: Date? { recording ? store.pending?.createdAt : nil }
    var meetings: [MeetingRecord] { store.meetings.sorted { $0.createdAt > $1.createdAt } }
    var notes: [NoteRecord] { store.notes ?? [] }
    /// The founder's personal vocabulary and aliases, in the order they were
    /// added. Search-only: nothing here rewrites a transcript or note.
    var personalVocabulary: [VocabularyEntry] { store.personalVocabulary ?? [] }
    /// Every stored memory fact (Build 23), in storage order. The review UI
    /// sorts them with `MemoryFactPlanner.ordered`/`visible`; storage order is
    /// never load-bearing.
    var facts: [MemoryFact] { store.facts ?? [] }
    /// Persisted daily recaps (Gate 3, M4), newest local day first. Recaps are
    /// rebuilt by `refreshDayRecapsIfNeeded`, never edited by hand.
    var dayRecaps: [DayRecap] {
        (store.recaps ?? []).sorted { $0.dayKey > $1.dayKey }
    }

    func dayRecap(forDayKey dayKey: String) -> DayRecap? {
        store.recaps?.first(where: { $0.dayKey == dayKey })
    }

    func dayRecap(for date: Date, calendar: Calendar = .current) -> DayRecap? {
        dayRecap(forDayKey: DayRecapCalendar.dayKey(for: date, calendar: calendar))
    }

    // MARK: - Chat history (Gate 4, R6)

    /// Stored Ask chat sessions, newest activity first. Empty when nothing was
    /// ever asked; the UI must not claim a history exists in that case.
    var chatSessions: [ChatSession] {
        (store.chatSessions ?? []).sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    func chatSession(_ id: UUID) -> ChatSession? {
        store.chatSessions?.first { $0.id == id }
    }

    /// False when the `chatSessions` key was never written, so Settings can
    /// tell "no chat history" apart from "history exists but is empty".
    var hasStoredChatSessions: Bool { store.chatSessions != nil }

    /// Records one Ask turn (question, answer, citation ids and the verbatim
    /// quotes they cite) in the session for `scope`, reusing today's live
    /// session for that scope so a follow-up continues it. Persisted in the
    /// same verified library write as everything else; returns the session id
    /// the view should keep showing.
    ///
    /// When `sessionID` is supplied by a pending recall answer, the turn is
    /// appended ONLY to that exact session and scope. If the selected session
    /// was deleted (or its scope changed) while the answer was in flight, the
    /// append is rejected with an error and NOTHING is persisted — a pending
    /// answer is never redirected into an unrelated conversation. Omitting
    /// `sessionID` keeps the original automatic-continuity behaviour.
    @discardableResult
    func appendChatTurn(
        _ turn: ChatTurn,
        scope: ChatScope,
        sessionID: UUID? = nil,
        now: Date = Date()
    ) throws -> UUID {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let existingSessions = store.chatSessions ?? []
        if let sessionID {
            guard let target = existingSessions.first(where: { $0.id == sessionID }),
                  target.scope.identity == scope.identity else {
                throw ProbeError("That chat is no longer available, so this answer was not saved.")
            }
        }
        let result = ChatHistory.appending(
            turn,
            to: existingSessions,
            scope: scope,
            sessionID: sessionID,
            now: now
        )
        if let sessionID {
            guard result.sessionID == sessionID,
                  result.sessions.contains(where: {
                      $0.id == sessionID && $0.turns.last?.id == turn.id
                  }) else {
                throw ProbeError("That chat is no longer available, so this answer was not saved.")
            }
        }
        var updated = store
        updated.chatSessions = result.sessions.isEmpty ? nil : result.sessions
        try persist(updated, meetingRowsChanged: false)
        return result.sessionID
    }

    /// Deletes one chat session (its turns go with it).
    func deleteChatSession(_ id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let existing = store.chatSessions, existing.contains(where: { $0.id == id }) else { return }
        var updated = store
        let remaining = ChatHistory.deleting(id, from: existing)
        updated.chatSessions = remaining.isEmpty ? nil : remaining
        try persist(updated, meetingRowsChanged: false)
    }

    /// Deletes all chat history in one write, writing nil so the envelope keeps
    /// its pre-history byte shape when the last session is cleared.
    func deleteAllChatSessions() throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard store.chatSessions != nil else { return }
        var updated = store
        updated.chatSessions = nil
        try persist(updated, meetingRowsChanged: false)
    }

    #if HOOTZ_PRIVACY
    /// Non-destructive merge of an encrypted-library archive snapshot into
    /// the current store (release backup restore). Rules:
    /// - Only missing IDs are added; an ID whose stored contents are exactly
    ///   equal (deterministic encoded bytes) is a no-op.
    /// - Any ID present on both sides with different contents rejects the
    ///   ENTIRE restore before anything is written; conflicting records are
    ///   never overwritten or silently dropped.
    /// - Current jobs, pending capture, post-transcription work, retention
    ///   tombstones and recap preferences are preserved untouched. No audio
    ///   or unfinished work is imported from an archive (the snapshot carries
    ///   only meetings, notes, facts and chat sessions).
    /// - Adopted in one persisted library transaction; recap rebuilds are
    ///   invalidated only for days touched by newly added meetings, and the
    ///   search revision advances only when search-visible data changed.
    func mergeRestoredLibrary(_ snapshot: LibraryTransferSnapshot) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let encoder = Self.libraryEncoder()
        func sameContents<T: Codable>(_ lhs: T, _ rhs: T) throws -> Bool {
            try encoder.encode(lhs) == encoder.encode(rhs)
        }
        func missingRecords<T: Codable>(
            _ label: String,
            existing: [T],
            id: (T) -> UUID,
            incoming: [T]
        ) throws -> [T] {
            var existingByID: [UUID: T] = [:]
            for item in existing { existingByID[id(item)] = item }
            var seenIncoming: [UUID: T] = [:]
            var additions: [T] = []
            for item in incoming {
                let key = id(item)
                if let prior = seenIncoming[key] {
                    guard try sameContents(prior, item) else {
                        throw ProbeError("The restored archive contains conflicting \(label) records for the same ID.")
                    }
                    continue
                }
                seenIncoming[key] = item
                if let current = existingByID[key] {
                    guard try sameContents(current, item) else {
                        throw ProbeError("A stored \(label) already exists with different contents, so nothing from the archive was applied.")
                    }
                    continue
                }
                additions.append(item)
            }
            return additions
        }
        let addedMeetings = try missingRecords(
            "meeting", existing: store.meetings, id: { $0.id }, incoming: snapshot.meetings
        )
        let addedNotes = try missingRecords(
            "note", existing: notes, id: { $0.id }, incoming: snapshot.notes
        )
        let addedFacts = try missingRecords(
            "memory", existing: facts, id: { $0.id }, incoming: snapshot.facts
        )
        let addedChatSessions = try missingRecords(
            "chat", existing: store.chatSessions ?? [], id: { $0.id },
            incoming: snapshot.chatSessions
        )
        guard !addedMeetings.isEmpty || !addedNotes.isEmpty
            || !addedFacts.isEmpty || !addedChatSessions.isEmpty else { return }
        var updated = store
        if !addedMeetings.isEmpty {
            updated.meetings.append(contentsOf: addedMeetings)
        }
        if !addedNotes.isEmpty {
            updated.notes = (updated.notes ?? []) + addedNotes
        }
        if !addedFacts.isEmpty {
            updated.facts = (updated.facts ?? []) + addedFacts
        }
        if !addedChatSessions.isEmpty {
            updated.chatSessions = (updated.chatSessions ?? []) + addedChatSessions
        }
        var affectedRecapDays: Set<String> = []
        if !addedMeetings.isEmpty {
            affectedRecapDays = Set(DayRecapPlanner.dayKeys(in: addedMeetings, calendar: .current))
            Self.invalidatingRecaps(forDayKeys: affectedRecapDays, in: &updated)
        }
        try persist(updated, meetingRowsChanged: !addedMeetings.isEmpty)
        if !addedMeetings.isEmpty {
            DownstreamService.noteLibraryRestored(addedMeetings)
        }
        if !affectedRecapDays.isEmpty {
            scheduleEditedDayRecapRefresh(dayKeys: affectedRecapDays)
        }
    }
    #endif

    // MARK: - Summary language and recap preferences (M5)

    /// UserDefaults keys. Each has a safe default, so a build that never wrote
    /// the key behaves exactly like the pre-M5 build (auto language, standard
    /// recap with action items, no notifications).
    private static let summaryLanguageKey = "hootz.summaryLanguage"
    private static let recapIncludeActionItemsKey = "hootz.recap.includeActionItems"
    private static let recapLengthKey = "hootz.recap.length"
    private static let privateNotificationsKey = "hootz.recap.privateNotifications"
    private static let librarySignposter = OSSignposter(
        subsystem: "com.hootz.gate0probe",
        category: "Library Performance"
    )
    #if DEBUG
    private static let skipRestoreRecaps = ProcessInfo.processInfo.arguments
        .contains("--hootz-profile-skip-restore-recaps")
    #endif

    private static func storedSummaryLanguage() -> SummaryLanguagePreference {
        SummaryLanguagePreference(
            storedValue: UserDefaults.standard.string(forKey: summaryLanguageKey)
        )
    }

    private static func storedRecapPreferences() -> RecapPreferences {
        let defaults = UserDefaults.standard
        var preferences = RecapPreferences.standard
        if defaults.object(forKey: recapIncludeActionItemsKey) != nil {
            preferences.includeActionItems = defaults.bool(forKey: recapIncludeActionItemsKey)
        }
        preferences.length = DayRecapLength(
            rawValue: defaults.string(forKey: recapLengthKey) ?? ""
        ) ?? .standard
        preferences.privateNotifications = defaults.bool(forKey: privateNotificationsKey)
        return preferences
    }

    private var summaryLanguageBacking = SpeechProbe.storedSummaryLanguage()
    private var recapPreferencesBacking = SpeechProbe.storedRecapPreferences()

    /// Auto / English / 中文 for generated recap labels and the model prompt.
    /// Changing it rewrites the persisted recaps (their text/labels change), so
    /// the next open shows the chosen language instead of a stale one.
    var summaryLanguage: SummaryLanguagePreference {
        get { summaryLanguageBacking }
        set {
            guard newValue != summaryLanguageBacking else { return }
            summaryLanguageBacking = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.summaryLanguageKey)
            refreshDayRecapsIfNeeded()
        }
    }

    /// Recap length, whether action items appear, and the (stored only) private
    /// notifications preference. Changing text-affecting preferences rewrites
    /// recaps; toggling notifications does not.
    var recapPreferences: RecapPreferences {
        get { recapPreferencesBacking }
        set {
            let textChanged = newValue.includeActionItems != recapPreferencesBacking.includeActionItems
                || newValue.length != recapPreferencesBacking.length
            guard newValue != recapPreferencesBacking else { return }
            recapPreferencesBacking = newValue
            let defaults = UserDefaults.standard
            defaults.set(newValue.includeActionItems, forKey: Self.recapIncludeActionItemsKey)
            defaults.set(newValue.length.rawValue, forKey: Self.recapLengthKey)
            defaults.set(newValue.privateNotifications, forKey: Self.privateNotificationsKey)
            if textChanged { refreshDayRecapsIfNeeded() }
        }
    }

    /// False when the `recaps` key was never written. Lets Settings/QA tell
    /// "no recaps yet" apart from "recaps exist and are all empty".
    var hasStoredRecaps: Bool { store.recaps != nil }

    // MARK: - Daily recap persistence (M4)

    /// In-flight work per local day, so no day is ever labelled complete while
    /// a capture or queued import for it is still processing. Terminal failed
    /// jobs are excluded: they are surfaced by the queue as "needs attention",
    /// not as an unfinished recap.
    private func pendingRecapCounts(calendar: Calendar = .current) -> [String: Int] {
        var counts: [String: Int] = [:]
        var countedSessions = Set<UUID>()
        for job in transcriptionJobs {
            switch job.state {
            case .queued, .claimed, .awaitingRetry:
                guard countedSessions.insert(job.sessionID).inserted else { continue }
                let key = DayRecapCalendar.dayKey(for: job.occurrenceDate, calendar: calendar)
                counts[key, default: 0] += 1
            case .failed, .completed, .cancelled:
                continue
            }
        }
        if let pending = store.pending, !countedSessions.contains(pending.id) {
            let key = DayRecapCalendar.dayKey(for: pending.createdAt, calendar: calendar)
            counts[key, default: 0] += 1
        }
        return counts
    }

    /// Refreshes after source mutations that require immediate invalidation.
    /// Restore uses a background pass so backfill does not delay browsing.
    @discardableResult
    func refreshDayRecapsIfNeeded(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> DayRecapPlanner.Refresh {
        guard storageReady else { return DayRecapPlanner.Refresh() }
        let signposter = Self.librarySignposter
        let interval = signposter.beginInterval("Refresh daily recaps", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Refresh daily recaps", interval) }
        let refresh = DayRecapPlanner.refresh(
            existing: store.recaps ?? [],
            meetings: store.meetings,
            pendingByDay: pendingRecapCounts(calendar: calendar),
            preferences: recapPreferences,
            languagePreference: summaryLanguage,
            calendar: calendar,
            now: now,
            membershipIndex: store.recapMembershipIndex
        )
        signposter.emitEvent(
            "Daily recap work",
            "meetings=\(self.store.meetings.count) membershipParses=\(refresh.parsedMembershipCount) rebuilt=\(refresh.rebuiltDayKeys.count) removed=\(refresh.removedDayKeys.count)"
        )
        guard persistRecapRefresh(refresh) else { return DayRecapPlanner.Refresh() }
        return refresh
    }

    private func persistRecapRefresh(_ refresh: DayRecapPlanner.Refresh) -> Bool {
        let index = refresh.membershipIndex ?? store.recapMembershipIndex
        guard refresh.didChange || index != store.recapMembershipIndex else { return true }
        var updated = store
        updated.recaps = refresh.recaps.isEmpty ? nil : refresh.recaps
        updated.recapMembershipIndex = index
        do {
            if let committedEnvelope, let committedMeetings {
                // Only the envelope changed. Use the existing atomic delta
                // transaction without encoding every meeting for comparison.
                let order = committedMeetings.map(\.id)
                let envelope = try Self.envelopePayload(for: updated)
                try LibraryDatabase.applyDelta(.init(
                    envelope: envelope,
                    expectedEnvelope: committedEnvelope,
                    expectedOrder: order,
                    targetOrder: order,
                    expected: [],
                    rowsToWrite: [],
                    deletedIDs: []
                ))
                self.committedEnvelope = envelope
                store = updated
                storeRevision &+= 1
                Self.librarySignposter.emitEvent("Recap envelope committed", "meetingRowsEncoded=0")
            } else {
                try persist(updated)
            }
            return true
        } catch {
            status = "Daily recaps could not be saved: \(error.localizedDescription)"
            return false
        }
    }

    /// Removes the stored recaps for affected days in the same library write
    /// as the source change, so a stale recap can never be displayed while
    /// the off-main rebuild is in flight. Unrelated recaps are untouched.
    private static func invalidatingRecaps(
        forDayKeys dayKeys: Set<String>,
        in store: inout MeetingStore
    ) {
        guard !dayKeys.isEmpty, let recaps = store.recaps else { return }
        let remaining = recaps.filter { !dayKeys.contains($0.dayKey) }
        guard remaining.count != recaps.count else { return }
        store.recaps = remaining.isEmpty ? nil : remaining
        // Membership index stays valid (day keys did not change); the next
        // refresh updates the affected day's entry as needed.
    }

    /// Cheap day membership for the day UI: reuses the persisted membership
    /// index when it is valid for the current meetings/calendar, otherwise
    /// falls back to the authoritative transcript scan. Never parses every
    /// transcript on the common warm path.
    func dayRecapMeetings(
        forDayKey dayKey: String,
        calendar: Calendar = .current
    ) -> [MeetingRecord] {
        DayRecapPlanner.meetings(
            store.meetings,
            on: dayKey,
            calendar: calendar,
            membershipIndex: store.recapMembershipIndex
        )
    }

    /// Schedules a targeted off-main rebuild for edited/affected days. Any
    /// earlier restore pass is left to finish; its generation check notices
    /// this edit and re-plans the current library, so two recap writers never
    /// race. Repeated edits while a targeted pass runs are coalesced.
    private func scheduleEditedDayRecapRefresh(dayKeys: Set<String>) {
        guard storageReady, !dayKeys.isEmpty else { return }
        if restoreRecapWork != nil {
            // The full restore pass validates its input revision on
            // completion and reschedules the current library when stale.
            return
        }
        if targetedRecapWork != nil {
            targetedRecapPendingKeys.formUnion(dayKeys)
            return
        }
        startTargetedRecapRefresh(dayKeys: dayKeys)
    }

    private func startTargetedRecapRefresh(dayKeys: Set<String>) {
        guard storageReady, !dayKeys.isEmpty else { return }
        let calendar = Calendar.current
        let input = TargetedRecapInput(
            dayKeys: dayKeys,
            meetingsGeneration: meetingsGeneration,
            calendar: calendar,
            language: summaryLanguage,
            length: recapPreferences.length,
            includeActionItems: recapPreferences.includeActionItems
        )
        let meetings = store.meetings
        let existing = store.recaps ?? []
        let membershipIndex = store.recapMembershipIndex
        let preferences = recapPreferences
        let pending = pendingRecapCounts(calendar: calendar)
        targetedRecapInputKeys = dayKeys
        let work = Task.detached(priority: .utility) {
            let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "Library Performance")
            let interval = signposter.beginInterval("Targeted daily recap plan", id: signposter.makeSignpostID())
            defer { signposter.endInterval("Targeted daily recap plan", interval) }
            let result = DayRecapPlanner.refresh(
                existing: existing,
                meetings: meetings,
                pendingByDay: pending,
                preferences: preferences,
                languagePreference: input.language,
                calendar: calendar,
                membershipIndex: membershipIndex,
                onlyDayKeys: dayKeys,
                isCancelled: { Task.isCancelled }
            )
            signposter.emitEvent(
                "Targeted recap work",
                "days=\(dayKeys.count) rebuilt=\(result.rebuiltDayKeys.count) removed=\(result.removedDayKeys.count)"
            )
            return result
        }
        targetedRecapWork = work
        Task { @MainActor [weak self] in
            let result = await work.value
            guard let self else { return }
            self.targetedRecapWork = nil
            let pendingKeys = self.targetedRecapPendingKeys
            self.targetedRecapPendingKeys = []
            if work.isCancelled {
                // Backgrounding cancels the pass; full restore refresh on the
                // next foreground rebuilds every invalidated day.
                self.targetedRecapInputKeys = []
                return
            }
            var retryKeys = pendingKeys
            if self.storageReady, self.targetedRecapInputStillCurrent(input) {
                let applied = self.applyTargetedRecapRefresh(result, dayKeys: input.dayKeys)
                if applied == .stale { retryKeys.formUnion(input.dayKeys) }
            } else {
                retryKeys.formUnion(input.dayKeys)
            }
            self.targetedRecapInputKeys = []
            if !retryKeys.isEmpty {
                self.scheduleEditedDayRecapRefresh(dayKeys: retryKeys)
            }
        }
    }

    private enum TargetedRecapApplyResult: Equatable { case applied, stale, failed }

    private func targetedRecapInputStillCurrent(_ input: TargetedRecapInput) -> Bool {
        input.meetingsGeneration == meetingsGeneration
            && input.calendar == Calendar.current
            && input.language == summaryLanguage
            && input.length == recapPreferences.length
            && input.includeActionItems == recapPreferences.includeActionItems
    }

    /// Patches only the requested day recaps into the current store. Other
    /// recaps, pending/queue fields and preferences come from the live store,
    /// so an unrelated checkpoint committed while the plan ran is preserved.
    private func applyTargetedRecapRefresh(
        _ result: DayRecapPlanner.Refresh,
        dayKeys: Set<String>
    ) -> TargetedRecapApplyResult {
        guard storageReady else { return .stale }
        var updated = store
        var recaps = updated.recaps ?? []
        let byKey = Dictionary(result.recaps.map { ($0.dayKey, $0) }, uniquingKeysWith: { first, _ in first })
        var changed = false
        for key in dayKeys {
            if let fresh = byKey[key] {
                if let index = recaps.firstIndex(where: { $0.dayKey == key }) {
                    if recaps[index] != fresh {
                        recaps[index] = fresh
                        changed = true
                    }
                } else {
                    recaps.append(fresh)
                    changed = true
                }
            } else if let index = recaps.firstIndex(where: { $0.dayKey == key }) {
                recaps.remove(at: index)
                changed = true
            }
        }
        recaps.sort { $0.dayKey > $1.dayKey }
        if let index = result.membershipIndex, index != updated.recapMembershipIndex {
            updated.recapMembershipIndex = index
            changed = true
        }
        guard changed else { return .applied }
        updated.recaps = recaps.isEmpty ? nil : recaps
        do {
            try persist(updated, meetingRowsChanged: false)
            return .applied
        } catch {
            status = "Daily recaps could not be saved: \(error.localizedDescription)"
            return .failed
        }
    }

    private func cancelTargetedRecapRefresh() {
        if let work = targetedRecapWork {
            targetedRecapPendingKeys.formUnion(targetedRecapInputKeys)
            work.cancel()
        } else {
            targetedRecapPendingKeys.removeAll()
            targetedRecapInputKeys.removeAll()
        }
    }

    private func restoreRecapInput() -> RestoreRecapInput {
        RestoreRecapInput(
            revision: storeRevision,
            calendar: .current,
            language: summaryLanguage,
            length: recapPreferences.length,
            includeActionItems: recapPreferences.includeActionItems
        )
    }

    private func scheduleRestoreRecaps() {
        guard storageReady, !recording, !busy, !startingCapture else { return }
        if let work = restoreRecapWork {
            retryCancelledRestoreRecaps = work.isCancelled
            return
        }
        let input = restoreRecapInput()
        guard completedRestoreRecapInput != input else { return }
        let meetings = store.meetings
        let existing = store.recaps ?? []
        let membershipIndex = store.recapMembershipIndex
        let preferences = recapPreferences
        let pending = pendingRecapCounts(calendar: input.calendar)
        let calendar = input.calendar
        let language = input.language
        let work = Task.detached(priority: .utility) {
            let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "Library Performance")
            let interval = signposter.beginInterval("Restore daily recap plan", id: signposter.makeSignpostID())
            defer { signposter.endInterval("Restore daily recap plan", interval) }
            let result = DayRecapPlanner.refresh(
                existing: existing,
                meetings: meetings,
                pendingByDay: pending,
                preferences: preferences,
                languagePreference: language,
                calendar: calendar,
                membershipIndex: membershipIndex,
                isCancelled: { Task.isCancelled }
            )
            signposter.emitEvent(
                "Restore recap work",
                "meetings=\(meetings.count) membershipParses=\(result.parsedMembershipCount) rebuilt=\(result.rebuiltDayKeys.count) removed=\(result.removedDayKeys.count)"
            )
            return result
        }
        restoreRecapWork = work
        Task { @MainActor [weak self] in
            let result = await work.value
            guard let self else { return }
            restoreRecapWork = nil
            let retry = retryCancelledRestoreRecaps
            retryCancelledRestoreRecaps = false
            if work.isCancelled {
                if retry { scheduleRestoreRecaps() }
                return
            }
            // Asset availability checks also set `busy`, but do not own the
            // store. This continuation is on MainActor; the input check
            // below prevents a stale result even if another task committed
            // while the planner was off actor.
            guard storageReady, !recording, !startingCapture else { return }
            guard restoreRecapInput() == input else {
                scheduleRestoreRecaps()
                return
            }
            if persistRecapRefresh(result) {
                var completed = input
                completed.revision = storeRevision
                completedRestoreRecapInput = completed
            }
        }
    }

    private func cancelRestoreRecaps() {
        retryCancelledRestoreRecaps = false
        restoreRecapWork?.cancel()
    }

    /// Forces one day's recap to be recomputed from current evidence (the
    /// Daily Recap screen's explicit refresh). Returns nil when that day has no
    /// meeting, in which case its stored recap is dropped — a deleted source
    /// never leaves a recap behind.
    @discardableResult
    func refreshDayRecap(
        forDayKey dayKey: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> DayRecap? {
        guard storageReady else { return nil }
        let inDay = DayRecapPlanner.meetings(
            store.meetings,
            on: dayKey,
            calendar: calendar,
            membershipIndex: store.recapMembershipIndex
        )
        var updated = store
        var recaps = updated.recaps ?? []
        guard !inDay.isEmpty else {
            recaps.removeAll { $0.dayKey == dayKey }
            guard recaps != (updated.recaps ?? []) else { return nil }
            updated.recaps = recaps.isEmpty ? nil : recaps
            try? persist(updated, meetingRowsChanged: false)
            return nil
        }
        let recap = DayRecapPlanner.compose(
            dayKey: dayKey,
            meetings: inDay,
            preferences: recapPreferences,
            languagePreference: summaryLanguage,
            calendar: calendar,
            now: now,
            additionalPendingCount: pendingRecapCounts(calendar: calendar)[dayKey] ?? 0
        )
        if let index = recaps.firstIndex(where: { $0.dayKey == dayKey }) {
            guard recaps[index] != recap else { return recap }
            recaps[index] = recap
        } else {
            recaps.append(recap)
        }
        recaps.sort { $0.dayKey > $1.dayKey }
        updated.recaps = recaps
        do {
            try persist(updated, meetingRowsChanged: false)
        } catch {
            status = "The daily recap could not be saved: \(error.localizedDescription)"
            return nil
        }
        return recap
    }
    /// Pair keys for suggested relationships the user explicitly dismissed.
    /// The map filters these out on every recompute, so regeneration never
    /// resurrects the same pair.
    var dismissedSuggestedRelationshipKeys: Set<String> {
        Set(store.dismissedSuggestedRelationships ?? [])
    }
    var hasPendingRecording: Bool { store.pending != nil }
    var needsAudioCleanup: Bool { store.pending?.transcriptSaved == true }
    private(set) var storageReady = false
    private var working = false
    /// C2 start reentrancy guard: true from the synchronous entry of start()
    /// until it fully returns, covering the microphone-permission await and
    /// any await inside, so no second start/session can interleave.
    private var startingCapture = false

    var busy: Bool {
        #if PERSONAL_BETA
        var onDeviceTaskRunning = false
        #if canImport(MLXAudioSTT)
        onDeviceTaskRunning = onDeviceTaskRunning || (!recording && polyglotTask != nil)
        #endif
        #if canImport(FluidAudio)
        onDeviceTaskRunning = onDeviceTaskRunning || (!recording && parakeetTask != nil)
        #endif
        return working || onDeviceTaskRunning
        #else
        return working
        #endif
    }
    var status = "Ready."
    var assets: [String] = []
    #if PERSONAL_BETA
    /// Build 6 recording limit in whole minutes, persisted in UserDefaults as
    /// whole seconds. Used only when `recordingTimerEnabled` is true; clamped
    /// to 1...120.
    var recordingLimitMinutes: Int {
        get { recordingLimitMinutesBacking }
        set {
            let clamped = min(max(newValue, 1), 120)
            recordingLimitMinutesBacking = clamped
            UserDefaults.standard.set(clamped * 60, forKey: Self.recordingLimitSecondsKey)
        }
    }

    /// C2 optional auto-stop timer. OFF by default (no arbitrary stop);
    /// armed only by an explicit choice, preserving an older build's
    /// explicitly selected minutes.
    var recordingTimerEnabled: Bool {
        get { recordingTimerEnabledBacking }
        set {
            recordingTimerEnabledBacking = newValue
            UserDefaults.standard.set(newValue, forKey: Self.recordingTimerEnabledKey)
        }
    }
    #endif

    #if PERSONAL_BETA && canImport(MLXAudioSTT)
    private func startCheckpointTimerIfNeeded() {
        guard store.pending?.engine == .polyglotLion else { return }
        liveDecodeRetryAfter = .distantPast
        // The timer wakes the loop; fresh file lengths decide what can be transcribed.
        checkpointTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.recording, !self.paused else { return }
                self.schedulePolyglotTranscription()
            }
        }
    }
    #endif

    #if PERSONAL_BETA && canImport(FluidAudio)
    private func startParakeetCheckpointTimerIfNeeded() {
        guard store.pending?.engine == .parakeetUltra else { return }
        parakeetLiveDecodeRetryAfter = .distantPast
        parakeetCheckpointTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.recording, !self.paused else { return }
                self.scheduleParakeetTranscription()
            }
        }
    }
    #endif

    /// Assigns the durable capture-source and transcription-work identities
    /// to a pending row (C1): both are derived deterministically from the
    /// row's existing session UUID through distinct typed namespaces, so a
    /// legacy row backfilled here gets exactly the identities every later
    /// read would derive, and any row already carrying them is returned
    /// unchanged (never reassigned, never rewritten on every restore).
    /// Used by every path that creates a pending row — real start,
    /// recovered audio, and the legacy build migrations — so identities
    /// exist before any transcription work begins.
    private static func pendingWithDurableIdentities(_ pending: PendingRecording) -> PendingRecording {
        var updated = pending
        if updated.captureSourceID == nil {
            updated.captureSourceID = StableIdentity.legacyCaptureSourceID(forMeetingID: pending.id)
        }
        if updated.transcriptionWorkID == nil {
            updated.transcriptionWorkID = StableIdentity.derived(
                namespace: "hootz.transcriptionWork.pending", seed: pending.id.uuidString
            )
        }
        return updated
    }

    func restore() {
        // Idempotent, cheap: keep the downstream writeback callback pointed at
        // this probe so a completed change scan writes its tasks back here.
        DownstreamService.onEvidenceReady = { [weak self] sourceID in
            Task { @MainActor in await self?.applyDownstreamEvidence(sourceID: sourceID) }
        }
        guard !recording, !busy else { return }
        let signposter = Self.librarySignposter
        let interval = signposter.beginInterval("Restore library", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Restore library", interval) }
        do {
            if !storageReady {
                let committed = try readCommittedLibrary()
                switch committed {
                case .v2(let library):
                    // A committed v2 library is authoritative. Any decode
                    // failure is surfaced for retry; there is no fallback to
                    // the older snapshot or JSON copy.
                    store = try decodeLibrary(library)
                    storeRevision &+= 1
                    meetingsGeneration &+= 1
                    searchLibraryRevision &+= 1
                    // Cache the committed encoding so subsequent persists
                    // write bounded deltas against exactly these bytes.
                    committedEnvelope = library.envelopePayload
                    committedMeetings = library.meetings
                case .v1Snapshot(let payload):
                    // Build 15's whole-store snapshot: decode it, then commit
                    // the split v2 form (envelope + per-meeting rows) as one
                    // verified unit before switching authority. A failure
                    // rolls back and leaves the v1 snapshot intact and
                    // retryable.
                    let migrated = try JSONDecoder().decode(MeetingStore.self, from: payload)
                    try persist(migrated)
                case .none:
                    if let data = try readIfPresent(history) {
                        // Validate and migrate the original bytes so no fields
                        // are dropped by re-encoding during the authority
                        // switch; the round trip is verified inside persist
                        // before anything commits.
                        let migrated = try JSONDecoder().decode(MeetingStore.self, from: data)
                        try persist(migrated)
                    } else {
                        // No database and no JSON: first run (or a migration
                        // that never committed), so the original Build 3
                        // migration may (re)run.
                        try migrateBuild3()
                    }
                }
                try removeIfPresent(legacyResult)
                storageReady = true
                status = "Ready."
            }
            // C1 backfill: a legacy pending row decoded without durable
            // capture-source/transcription-work identities gets them
            // derived once from its existing session UUID and persisted
            // here — before any transcription work can begin. Completed
            // legacy meetings are never touched: no rows are rewritten and
            // no fake work is queued for them; their capture source
            // resolves lazily via MeetingRecord.resolvedCaptureSourceID.
            if let pending = store.pending,
               pending.captureSourceID == nil || pending.transcriptionWorkID == nil {
                var updated = store
                updated.pending = Self.pendingWithDurableIdentities(pending)
                try persist(updated, meetingRowsChanged: false)
            }
            if needsAudioCleanup {
                deleteAudio()
            } else if let pending = store.pending, pending.usesPartStorage {
                // C3: a parts session is verified by its persisted capture
                // source only — never by `sample.caf` presence. Any recovery
                // failure (inaccessible while locked, a gap, a suspect part)
                // keeps the pending row and reports the honest status so a
                // later restore can retry; only positive evidence of zero
                // parts clears the row.
                do {
                    let recovery = try captureRecovery(for: pending)
                    guard recovery.totalRecoveredFrames >= (pending.recordedSampleCount ?? 0) else {
                        throw ProbeError("Some recorded audio is missing. The remaining audio was preserved.")
                    }
                    if recovery.parts.isEmpty {
                        var updated = store
                        updated.pending = nil
                        try persist(updated, meetingRowsChanged: false)
                        status = "No audio was saved."
                    } else {
                        let recovered = pending.partCaptureFinished != true
                            && pending.captureGaps?.contains(where: { $0.kind == .recoveredWithoutFinish }) != true
                        if recovered || pending.recordedSampleCount != recovery.totalRecoveredFrames {
                            var updated = store
                            updated.pending?.recordedSampleCount = recovery.totalRecoveredFrames
                            if recovered {
                                updated.pending?.captureGaps = (pending.captureGaps ?? [])
                                    + [CaptureGapEvent(kind: .recoveredWithoutFinish, at: Date())]
                            }
                            try persist(updated, meetingRowsChanged: false)
                        }
                        // C5 recovery handoff: verified recovered parts move
                        // to the queue atomically (park finalizes any open
                        // tail, then detaches pending only after the job
                        // commit lands). A throw (locked storage, nil frozen
                        // engine) leaves the stamped pending row intact for
                        // manual retry and for the next activation's retry.
                        var handedOff = false
                        do {
                            handedOff = try parkPartCaptureJob(pendingID: pending.id) != nil
                        } catch {
                            handedOff = false
                        }
                        // An open `.partial.pcm` means the process ended before
                        // the capture was finished; say so instead of implying
                        // a clean stop. A recorded failure is reported as such.
                        if handedOff && !pending.hasCaptureFailure {
                            status = "An earlier recording is queued for transcription."
                        } else if pending.hasCaptureFailure {
                            status = "An earlier recording failed; its captured audio is kept for manual retry or deletion."
                        } else if pending.partCaptureFinished == true && recovery.inprogressPart == nil {
                            status = "An earlier recording is available for retry or deletion."
                        } else {
                            status = "An earlier recording ended without a verified finish. Its recovered audio is kept for retry or deletion."
                        }
                    }
                } catch {
                    status = "An earlier recording's audio is kept but not readable yet: \(error.localizedDescription)"
                }
            } else if let createdAt = try fileDateIfPresent(audio) {
                if store.pending == nil {
                    var updated = store
                    updated.pending = Self.pendingWithDurableIdentities(PendingRecording(id: UUID(), createdAt: createdAt))
                    try persist(updated, meetingRowsChanged: false)
                }
                status = "An earlier recording is available for retry or deletion."
            } else if hasPendingRecording {
                // Legacy CAF rows only: with no durable storage marker, the
                // single sample.caf is the whole audio evidence, exactly as
                // before C3.
                var updated = store
                updated.pending = nil
                try persist(updated, meetingRowsChanged: false)
                status = "No audio was saved."
            }
            // C5: every successful activation/restore also adopts any
            // committed AudioImportStore manifests into the durable queue
            // (idempotent; no-op when nothing new is committed). This is
            // the existing activation entry — views call restore() on
            // launch and foreground, so no new lifecycle hook is needed.
            scheduleImportAdoption()
            // C7: resume durable automatic retirement of verified-complete
            // temporary audio after a crash/termination between promotion and
            // deletion. Honor retention, shared references and legacy jobs.
            retireAutoEligibleCompletedAudio()
            // C7: sweep capture-part scratch directories no live pending row
            // or queued job references and that are older than the age bound.
            // Runs off the main actor; the legacy `HootzSpeechProbe` files and
            // the import store directories are never in its scope.
            scheduleOrphanPartSweep()
        } catch {
            storageReady = false
            status = "Unable to open local meeting storage: \(error.localizedDescription)"
        }
        // Show saved recaps immediately; backfill separately from restore.
        guard storageReady else { return }
        wakePostTranscriptionWork()
        #if DEBUG
        if Self.skipRestoreRecaps {
            signposter.emitEvent("Restore recaps bypassed")
            return
        }
        #endif
        scheduleRestoreRecaps()
    }

    private func readCommittedLibrary() throws -> LibraryDatabase.CommittedState {
        let signposter = Self.librarySignposter
        let interval = signposter.beginInterval("Read committed library", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Read committed library", interval) }
        return try LibraryDatabase.committedState()
    }

    private func migrateBuild3() throws {
        let audioDate = try fileDateIfPresent(audio)
        var migrated = MeetingStore()
        if let data = try readIfPresent(legacyResult) {
            let passes = try JSONDecoder().decode([MeetingTranscriptPass].self, from: data)
            let id = UUID()
            let createdAt = try fileDateIfPresent(legacyResult) ?? Date()
            migrated.meetings.append(MeetingRecord(
                id: id, title: "Earlier speech comparison", createdAt: createdAt, passes: passes
            ))
            // Build 3 removed passes.json before recording again, so a completed
            // result paired with sample.caf means its cleanup was interrupted.
            if let audioDate, passes.contains(where: { !$0.text.isEmpty }) {
                migrated.pending = Self.pendingWithDurableIdentities(
                    PendingRecording(id: id, createdAt: audioDate, transcriptSaved: true)
                )
            }
        }
        if let audioDate, migrated.pending == nil {
            migrated.pending = Self.pendingWithDurableIdentities(
                PendingRecording(id: UUID(), createdAt: audioDate)
            )
        }
        if !migrated.meetings.isEmpty || migrated.pending != nil {
            try persist(migrated)
        }
    }

    /// Persists the store as one verified library transaction.
    ///
    /// `meetingRowsChanged: false` is an explicit promise from the caller
    /// that `updated.meetings` is byte-for-byte the same array as `store`'s
    /// (queue/pending/facts/notes/chat/recap writes). It lets the hot
    /// checkpoint path skip re-encoding every meeting row just to discover
    /// none changed; it is still defensively checked by row count and ID
    /// order, falling back to the full comparison if that ever disagrees.
    private func persist(_ updated: MeetingStore, meetingRowsChanged: Bool = true) throws {
        let signposter = Self.librarySignposter
        let interval = signposter.beginInterval("Persist library", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Persist library", interval) }
        // The audio directory is still needed for recordings and the legacy
        // safety copy, so keep it created and excluded from backup as before.
        var protectedDirectory = directory
        try FileManager.default.createDirectory(at: protectedDirectory, withIntermediateDirectories: true)
        var settings = URLResourceValues()
        settings.isExcludedFromBackup = true
        try protectedDirectory.setResourceValues(settings)
        if let envelope = committedEnvelope, let rows = committedMeetings {
            // Bounded path for an already-committed v2 library: one small
            // envelope row plus only the meeting rows whose payload or
            // position actually changed, in a single transaction. The
            // committed bytes this delta was computed against are verified
            // inside the transaction before anything is applied, so a
            // concurrent or stale writer fails loudly instead of being
            // silently overwritten; the written bytes, final order, and
            // every rewritten row are read back before the commit. On any
            // failure the transaction rolls back, this method throws, the
            // in-memory store keeps the last committed state, and the
            // previous committed library stays authoritative. The Build 15
            // snapshot table and meetings.json are never rewritten.
            let delta = try Self.libraryDelta(
                from: updated,
                committedEnvelope: envelope,
                committedRows: rows,
                meetingRowsChanged: meetingRowsChanged
            )
            let rowsChanged = !delta.delta.rowsToWrite.isEmpty || !delta.delta.deletedIDs.isEmpty
            let searchChanged = rowsChanged
                || store.notes != updated.notes
                || store.personalVocabulary != updated.personalVocabulary
                || store.facts != updated.facts
            signposter.emitEvent(
                "Library transaction",
                "meetings=\(updated.meetings.count) rowsWritten=\(delta.delta.rowsToWrite.count) rowsDeleted=\(delta.delta.deletedIDs.count)"
            )
            try LibraryDatabase.applyDelta(delta.delta)
            committedEnvelope = delta.delta.envelope
            committedMeetings = delta.committedRows
            store = updated
            storeRevision &+= 1
            if rowsChanged { meetingsGeneration &+= 1 }
            if searchChanged { searchLibraryRevision &+= 1 }
            return
        }
        // First write (or the v1/JSON migration): commit the envelope plus
        // every meeting row as a single verified unit, exactly as before.
        // The exact encoded bytes of every row are verified by reading them
        // back inside the transaction before it commits; on any failure the
        // transaction rolls back and this method throws, leaving the
        // in-memory store untouched and the previous committed library
        // authoritative.
        let encoded = try Self.encodedLibrary(from: updated)
        try LibraryDatabase.saveLibrary(envelope: encoded.envelope, meetings: encoded.rows)
        committedEnvelope = encoded.envelope
        committedMeetings = encoded.rows
        store = updated
        storeRevision &+= 1
        meetingsGeneration &+= 1
        searchLibraryRevision &+= 1
    }

    /// The library encoder. Key order is sorted so the encoded bytes are
    /// deterministic — byte-comparing two encodings of the same value is
    /// only sound with `.sortedKeys`, because unsorted keyed output follows
    /// container write order and has shown run-to-run variance in the
    /// simulator. Rows committed by earlier builds (unsorted bytes) simply
    /// compare unequal once and are rewritten sorted, which the delta path
    /// handles as an ordinary row update.
    private static func libraryEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// Encodes a value and proves the round trip is lossless by decoding it
    /// and re-encoding the decoded value: the decoded value must be
    /// semantically identical (decode succeeded with the same type) and its
    /// re-encoded bytes must match, so the authority switch cannot silently
    /// drop fields.
    private static func verifiedPayload<T: Codable>(_ value: T) throws -> Data {
        let encoder = libraryEncoder()
        let payload = try encoder.encode(value)
        let reparsed = try JSONDecoder().decode(T.self, from: payload)
        let reencoded = try encoder.encode(reparsed)
        guard reencoded == payload else {
            throw ProbeError("The meeting library did not survive re-encoding unchanged.")
        }
        return payload
    }

    /// Splits a store into the v2 library shape: the envelope payload plus
    /// one encoded `MeetingRecord` per meeting, keyed by its existing stable
    /// UUID and in the v1 array order.
    private static func encodedLibrary(
        from store: MeetingStore
    ) throws -> (envelope: Data, rows: [LibraryDatabase.StoredMeeting]) {
        let envelope = try verifiedEnvelope(for: store)
        var rows: [LibraryDatabase.StoredMeeting] = []
        for meeting in store.meetings {
            rows.append(LibraryDatabase.StoredMeeting(
                id: meeting.id, payload: try verifiedPayload(meeting)
            ))
        }
        return (envelope, rows)
    }

    /// Deterministic envelope encoding (sorted keys, so equal stores encode
    /// to identical bytes). Fast path for delta commits: `applyDelta` already
    /// reads the written envelope back byte-for-byte inside its transaction
    /// and refuses to commit a mismatch, so hot checkpoints do not need a
    /// second decode/re-encode round trip of the whole envelope.
    private static func envelopePayload(for store: MeetingStore) throws -> Data {
        try libraryEncoder().encode(libraryEnvelope(for: store))
    }

    private static func libraryEnvelope(for store: MeetingStore) -> LibraryEnvelope {
        LibraryEnvelope(
            pending: store.pending,
            notes: store.notes,
            dismissedSuggestedRelationships: store.dismissedSuggestedRelationships,
            transcriptionQueue: store.transcriptionQueue,
            personalVocabulary: store.personalVocabulary,
            facts: store.facts,
            recaps: store.recaps,
            recapMembershipIndex: store.recapMembershipIndex,
            chatSessions: store.chatSessions,
            postTranscriptionWork: store.postTranscriptionWork,
            retiredImportCandidateIDs: store.retiredImportCandidateIDs,
            meetingCount: store.meetings.count
        )
    }

    /// Full round-trip verified encoding, reserved for the first migration
    /// write that makes v2 authoritative (`saveLibrary`).
    private static func verifiedEnvelope(for store: MeetingStore) throws -> Data {
        try verifiedPayload(libraryEnvelope(for: store))
    }

    /// Computes the bounded delta from the committed v2 library encoding to
    /// the updated store: the new envelope payload, the rows to delete, and
    /// only the rows whose payload or position actually changed. Unchanged
    /// meetings keep their committed bytes (they are encoded for the
    /// comparison only — never decoded, parsed, or rewritten), and a
    /// pending-recording checkpoint therefore reads and writes just the
    /// envelope row. Also returns the new committed row encoding to cache.
    private static func libraryDelta(
        from updated: MeetingStore,
        committedEnvelope: Data,
        committedRows: [LibraryDatabase.StoredMeeting],
        meetingRowsChanged: Bool
    ) throws -> (delta: LibraryDatabase.LibraryDelta, committedRows: [LibraryDatabase.StoredMeeting]) {
        let encoder = libraryEncoder()
        let envelope = try envelopePayload(for: updated)
        guard Set(updated.meetings.map(\.id)).count == updated.meetings.count else {
            throw ProbeError("Refusing to store duplicate meeting IDs.")
        }
        if !meetingRowsChanged,
           updated.meetings.count == committedRows.count,
           zip(updated.meetings, committedRows).allSatisfy({ $0.id == $1.id }) {
            // Hot envelope-only path: no meeting row was encoded, compared,
            // or rewritten; SQLite still verifies the envelope bytes, row
            // order, and committed state inside the transaction.
            let order = committedRows.map(\.id)
            let delta = LibraryDatabase.LibraryDelta(
                envelope: envelope,
                expectedEnvelope: committedEnvelope,
                expectedOrder: order,
                targetOrder: order,
                expected: [],
                rowsToWrite: [],
                deletedIDs: []
            )
            return (delta, committedRows)
        }
        if !meetingRowsChanged {
            // Defensive fallback: the caller's promise disagreed with the
            // committed ID order; do the full row comparison rather than
            // writing an incorrect delta.
            return try libraryDelta(
                from: updated,
                committedEnvelope: committedEnvelope,
                committedRows: committedRows,
                meetingRowsChanged: true
            )
        }
        var committedIndex: [UUID: Int] = [:]
        for (index, row) in committedRows.enumerated() {
            guard committedIndex[row.id] == nil else {
                throw ProbeError("The committed meeting library contains duplicate meeting IDs.")
            }
            committedIndex[row.id] = index
        }
        var targetOrder: [UUID] = []
        var rowsToWrite: [LibraryDatabase.RowWrite] = []
        var newCommittedRows: [LibraryDatabase.StoredMeeting] = []
        for (index, meeting) in updated.meetings.enumerated() {
            targetOrder.append(meeting.id)
            guard let committedPosition = committedIndex[meeting.id] else {
                // New meeting: round-trip-verified encoding, appended with
                // its final position.
                let payload = try verifiedPayload(meeting)
                rowsToWrite.append(LibraryDatabase.RowWrite(id: meeting.id, position: index, payload: payload))
                newCommittedRows.append(LibraryDatabase.StoredMeeting(id: meeting.id, payload: payload))
                continue
            }
            let committedPayload = committedRows[committedPosition].payload
            let candidate = try encoder.encode(meeting)
            if candidate == committedPayload {
                // Unchanged row: keep the committed bytes; only a position
                // change (an earlier row was removed) rewrites it.
                if committedPosition != index {
                    rowsToWrite.append(
                        LibraryDatabase.RowWrite(id: meeting.id, position: index, payload: committedPayload)
                    )
                }
                newCommittedRows.append(LibraryDatabase.StoredMeeting(id: meeting.id, payload: committedPayload))
            } else {
                // Changed row: the deterministic encoding differs from the
                // committed bytes, so the new payload is round-trip
                // verified and written with its final position.
                let payload = try verifiedPayload(meeting)
                rowsToWrite.append(LibraryDatabase.RowWrite(id: meeting.id, position: index, payload: payload))
                newCommittedRows.append(LibraryDatabase.StoredMeeting(id: meeting.id, payload: payload))
            }
        }
        let targetSet = Set(targetOrder)
        let deletedIDs = committedRows.map(\.id).filter { !targetSet.contains($0) }
        // The stale-writer guard covers every existing row this delta
        // rewrites.
        let rewrittenExisting = Set(rowsToWrite.map(\.id))
        let expected = committedRows.filter { rewrittenExisting.contains($0.id) }
        let delta = LibraryDatabase.LibraryDelta(
            envelope: envelope,
            expectedEnvelope: committedEnvelope,
            expectedOrder: committedRows.map(\.id),
            targetOrder: targetOrder,
            expected: expected,
            rowsToWrite: rowsToWrite,
            deletedIDs: deletedIDs
        )
        return (delta, newCommittedRows)
    }

    /// Rebuilds the in-memory store from a committed v2 library. Each row's
    /// decoded record must carry the row's stable UUID; a mismatch is
    /// surfaced as corruption, never silently skipped.
    private func decodeLibrary(_ library: LibraryDatabase.Library) throws -> MeetingStore {
        let signposter = Self.librarySignposter
        let interval = signposter.beginInterval("Decode library", id: signposter.makeSignpostID())
        defer { signposter.endInterval("Decode library", interval) }
        let envelope = try JSONDecoder().decode(LibraryEnvelope.self, from: library.envelopePayload)
        guard envelope.meetingCount == library.meetings.count else {
            throw ProbeError("The stored meeting library is missing meeting rows.")
        }
        var meetings: [MeetingRecord] = []
        for row in library.meetings {
            let record = try JSONDecoder().decode(MeetingRecord.self, from: row.payload)
            guard record.id == row.id else {
                throw ProbeError("A stored meeting row does not match its stable ID.")
            }
            meetings.append(record)
        }
        return MeetingStore(
            meetings: meetings,
            pending: envelope.pending,
            notes: envelope.notes,
            dismissedSuggestedRelationships: envelope.dismissedSuggestedRelationships,
            transcriptionQueue: envelope.transcriptionQueue,
            personalVocabulary: envelope.personalVocabulary,
            facts: envelope.facts,
            recaps: envelope.recaps,
            recapMembershipIndex: envelope.recapMembershipIndex,
            chatSessions: envelope.chatSessions,
            postTranscriptionWork: envelope.postTranscriptionWork,
            retiredImportCandidateIDs: envelope.retiredImportCandidateIDs
        )
    }

    // MARK: - C5 durable transcription queue + import adoption
    //
    // Adoption + unified scheduler: `restore()` adopts committed imports
    // and hands recovered parts captures to the queue; `finishPartCapture`
    // hands finished parts recordings over the same way. The single
    // foreground scheduler claims capture jobs before imports, normalizes
    // imports via AudioImportNormalizer, transcribes prepared parts with
    // each job's frozen engine, checkpoints cursor + transcript fragments
    // per window/part, and promotes exactly one meeting + job completion
    // in a single transaction. Legacy `sample.caf` pending rows keep their
    // existing manual/automatic paths untouched (separate handoff).

    private let audioImportStore = AudioImportStore()
    private var importAdoptionTask: Task<Int, Never>?
    /// Manifest failures from the most recent adoption pass (unreadable
    /// manifests etc.), kept for a future queue UI; empty when clean.
    private(set) var lastImportAdoptionFailures: [AudioImportFailure] = []
    /// How many imports the most recent adoption pass newly queued.
    private(set) var lastAdoptedImportCount = 0

    /// The durable queue as last committed (empty when never written).
    var transcriptionJobs: [TranscriptionJob] { store.transcriptionQueue ?? [] }

    /// Jobs still awaiting work: queued, or failed transiently and waiting
    /// out their retry time. Claimed/failed/completed/cancelled excluded.
    var queuedTranscriptionJobCount: Int {
        transcriptionJobs.filter {
            $0.state == .queued || $0.state == .awaitingRetry
        }.count
    }

    // MARK: - U5 measured catch-up estimate (read-only)

    /// U5: a measured fallback catch-up rate for `engine`, aggregated across
    /// every queued or finished job of that engine that carries a trustworthy
    /// measurement (sum of audio seconds ÷ sum of processing seconds). It only
    /// ever describes work this device actually did, so a fresh install has
    /// none — and the UI then abstains rather than inventing a speed.
    func measuredCatchUpRate(for engine: SpeechEngineKind) -> Double? {
        var audio: Double = 0
        var seconds: Double = 0
        for job in transcriptionJobs where job.engine == engine {
            // Only jobs whose own measurement is trustworthy contribute, so a
            // failed window that spent time without advancing cannot skew it.
            guard TranscriptionCatchUpEstimator.lifetimeRate(job) != nil else { continue }
            audio += Double(max(0, job.sampleCursor)) / TranscriptionCatchUpEstimator.sampleRate
            seconds += max(0, job.processingSeconds ?? 0)
        }
        return TranscriptionCatchUpRate(audioSeconds: audio, processingSeconds: seconds).rate
    }

    /// U5: remaining processing time for one job, in wall-clock seconds, or
    /// nil when the stored fields cannot support an honest number.
    func transcriptionCatchUpEstimate(for job: TranscriptionJob) -> Double? {
        TranscriptionCatchUpEstimator.remainingEstimate(
            for: job,
            fallbackRate: measuredCatchUpRate(for: job.engine)
        )
    }

    /// U5: the numbers behind the queue view's one-line coverage summary.
    /// Nil when nothing is queued.
    func transcriptionCatchUpCoverage() -> TranscriptionCatchUpCoverage? {
        var fallbackRates: [SpeechEngineKind: Double] = [:]
        for engine in SpeechEngineKind.allCases {
            if let rate = measuredCatchUpRate(for: engine) { fallbackRates[engine] = rate }
        }
        return TranscriptionCatchUpEstimator.coverage(
            jobs: transcriptionJobs,
            fallbackRates: fallbackRates,
            pendingBytes: transcriptionQueuePendingBytes
        )
    }

    /// U5 backlog storage: audio bytes still owned by queued/claimed/retrying
    /// jobs, read from the cached C7 accounting snapshot (attribute-only)
    /// instead of a fresh disk scan. Nil until an accounting pass has run, or
    /// when none of the queue's directories appear in it — callers then omit
    /// the byte figure rather than claiming zero.
    var transcriptionQueuePendingBytes: Int64? {
        guard let report = storageReport else { return nil }
        let active = transcriptionJobs.filter { job in
            (job.state == .queued || job.state == .claimed || job.state == .awaitingRetry)
                && job.audioRemovedAt == nil
        }
        guard !active.isEmpty else { return nil }
        // Per capture-source bytes (both the job's own directory and an
        // import's prepared scratch copy) and per import candidate bytes.
        var bytesByCaptureSource: [String: Int64] = [:]
        for usage in report.capturePartSources {
            bytesByCaptureSource[usage.captureSourceID, default: 0] += usage.byteCount
        }
        var bytesByImportCandidate: [String: Int64] = [:]
        for usage in report.importUsages {
            bytesByImportCandidate[usage.candidateID, default: 0] += usage.byteCount
        }
        var seen: Set<String> = []
        var total: Int64 = 0
        for job in active {
            var captureKeys: [String] = []
            if let id = job.locator.captureSourceID?.uuidString { captureKeys.append(id) }
            if let id = job.prepared?.captureSourceID.uuidString { captureKeys.append(id) }
            for key in captureKeys {
                guard seen.insert("capture:" + key).inserted else { continue }
                total += bytesByCaptureSource[key] ?? 0
            }
            if let id = job.locator.importCandidateID?.uuidString,
               seen.insert("import:" + id).inserted {
                total += bytesByImportCandidate[id] ?? 0
            }
        }
        return total > 0 ? total : nil
    }

    /// Joins any in-flight adoption, otherwise starts one and returns how
    /// many imports it newly queued. Called on activation (via `restore()`)
    /// and after a successful import commit.
    func adoptCommittedImports() async -> Int {
        if let inFlight = importAdoptionTask {
            return await inFlight.value
        }
        let task = Task { await performImportAdoption() }
        importAdoptionTask = task
        let adopted = await task.value
        importAdoptionTask = nil
        return adopted
    }

    private func scheduleImportAdoption() {
        guard storageReady else { return }
        Task { _ = await adoptCommittedImports() }
    }

    /// One adoption pass with stale-writer reconciliation: manifests are
    /// scanned off the import-store actor, then merged into a *fresh*
    /// snapshot of the store — re-read after the await, so a capture started
    /// or finished during the scan is preserved — and persisted through the
    /// usual envelope delta. If that persist fails because another writer
    /// committed first, the committed library is reloaded and the merge
    /// retried against it; existing jobs are never duplicated or
    /// overwritten (the one narrow exception: a still-`queued` adopted job
    /// whose manifest occurrence date was later re-confirmed takes the new
    /// date, and nothing else). A pass with nothing new writes nothing.
    private func performImportAdoption() async -> Int {
        guard storageReady else { return 0 }
        // Frozen into every job this pass creates; never consulted again
        // for those jobs, so a later setting change cannot redirect them.
        let engine = SpeechEngineSettings.shared.engine
        // Orphan import staging directories that crashed before their manifest
        // was written are reclaimed after the shared age bound; a directory
        // with any manifest is never touched here.
        let sweptOrphans = await audioImportStore.sweepOrphanStagingDirectories(
            olderThan: HootzStoragePolicy.orphanScratchMinimumAge
        )
        if sweptOrphans > 0 {
            Self.storageLog.info("Orphan import staging sweep removed \(sweptOrphans) directories")
        }
        // Explicitly deleted import jobs leave a durable tombstone. Retry
        // removing their directory only when no remaining job references it
        // (a shared retranscription job keeps its audio).
        let retiredCandidates = Set(store.retiredImportCandidateIDs ?? [])
        let referencedImports = Set(transcriptionJobs.compactMap(\.locator.importCandidateID))
        for candidateID in retiredCandidates where !referencedImports.contains(candidateID) {
            _ = await audioImportStore.removeRetiredCandidateDirectory(candidateID: candidateID)
        }
        for _ in 0..<3 {
            let report = await audioImportStore.adoptCommitted()
            lastImportAdoptionFailures = report.failures
            let merged = Self.storeByAdoptingCommittedImports(
                store, candidates: report.candidates, engine: engine, now: Date()
            )
            guard merged.changed else {
                lastAdoptedImportCount = 0
                return 0
            }
            do {
                try persist(merged.store, meetingRowsChanged: false)
                lastAdoptedImportCount = merged.adoptedCount
                // Freshly adopted imports are immediately schedulable
                // (the confirmed-import entry point funnels through here).
                scheduleImportScheduler()
                return merged.adoptedCount
            } catch {
                // Stale snapshot: reload the committed library and re-merge
                // against it instead of overwriting the other writer.
                guard reloadCommittedStore() else { break }
            }
        }
        // Adoption is retried on the next activation/commit; the recording
        // status line is left untouched and failures stay inspectable via
        // `lastImportAdoptionFailures`.
        lastAdoptedImportCount = 0
        return 0
    }

    private func reloadCommittedStore() -> Bool {
        do {
            switch try LibraryDatabase.committedState() {
            case .v2(let library):
                store = try decodeLibrary(library)
                storeRevision &+= 1
                meetingsGeneration &+= 1
                searchLibraryRevision &+= 1
                committedEnvelope = library.envelopePayload
                committedMeetings = library.meetings
                return true
            case .v1Snapshot, .none:
                return false
            }
        } catch {
            return false
        }
    }

    /// Pure adoption merge: appends one queued job per committed manifest
    /// not already represented (by job ID, session ID, or — defensively —
    /// SHA-256 fingerprint). Job IDs are deterministic derivations of the
    /// candidate IDs, so replaying adoption after a crash lands on the
    /// same job instead of a duplicate.
    private static func storeByAdoptingCommittedImports(
        _ store: MeetingStore,
        candidates: [StagedAudioImport],
        engine: SpeechEngineKind,
        now: Date
    ) -> (store: MeetingStore, adoptedCount: Int, changed: Bool) {
        var jobs = store.transcriptionQueue ?? []
        var adoptedCount = 0
        var changed = false
        let retiredCandidates = Set(store.retiredImportCandidateIDs ?? [])
        for candidate in candidates where candidate.state == .committed {
            // An import job the user explicitly deleted must never be
            // resurrected as a fresh queued job from a leftover committed
            // manifest on the next activation.
            guard !retiredCandidates.contains(candidate.candidateID) else { continue }
            let jobID = StableIdentity.derived(
                namespace: "hootz.transcriptionWork.import",
                seed: candidate.candidateID.uuidString
            )
            if let index = jobs.firstIndex(where: {
                $0.id == jobID || $0.sessionID == candidate.candidateID
            }) {
                var existing = jobs[index]
                if existing.state == .queued,
                   existing.locator.kind == .importedAudio,
                   existing.locator.fingerprint == candidate.sha256,
                   existing.occurrenceDate != candidate.occurrenceDate {
                    existing.occurrenceDate = candidate.occurrenceDate
                    existing.updatedAt = now
                    jobs[index] = existing
                    changed = true
                }
                continue
            }
            if jobs.contains(where: {
                $0.locator.kind == .importedAudio
                    && $0.locator.fingerprint == candidate.sha256
            }) {
                continue
            }
            jobs.append(TranscriptionJob(
                id: jobID,
                sessionID: candidate.candidateID,
                sourceID: candidate.sourceID,
                occurrenceDate: candidate.occurrenceDate,
                engine: engine,
                state: .queued,
                locator: TranscriptionAudioLocator(
                    kind: .importedAudio,
                    importCandidateID: candidate.candidateID,
                    stagedFileName: candidate.stagedFileName,
                    format: candidate.format,
                    fingerprint: candidate.sha256,
                    byteCount: candidate.byteCount,
                    durationSeconds: candidate.durationSeconds
                ),
                createdAt: candidate.importedAt,
                updatedAt: now
            ))
            adoptedCount += 1
            changed = true
        }
        guard changed else { return (store, 0, false) }
        var updated = store
        updated.transcriptionQueue = jobs
        return (updated, adoptedCount, true)
    }

    /// Atomically hands a finished or recovered part capture to the queue:
    /// verifies the parts (finalizing any adopted in-progress tail through
    /// `CapturePartWriter` so queued audio is committed parts only),
    /// clones the pending row's frozen engine, capture-source/transcription
    /// identities, pre-existing Polyglot cursor + transcript lines and
    /// capture events into a prepared capture job, and detaches the
    /// pending slot — job append + `pending = nil` in ONE envelope
    /// transaction, so the pending row is only ever released after the
    /// durable job commit succeeds. Any throw before that persist (locked
    /// storage, unreadable/unfinalizable parts, cursor beyond verified
    /// frames, no frozen engine) leaves the pending row and its files
    /// exactly as they were for the caller's fallback/manual retry.
    /// `additionalCaptureGaps` carries finish-time events not yet stamped
    /// on the row (failure/interruption/timed stop at Finish). Returns nil
    /// only when recovery positively proves zero frames. Idempotent: a job
    /// already parked for this session is returned and any lingering
    /// pending row is detached in the same transaction. A capture recorded
    /// as failed parks as `.failed` — never claimed automatically, but a
    /// manual `retryTranscriptionJob` requeues it with files intact.
    func parkPartCaptureJob(
        pendingID: UUID,
        additionalCaptureGaps: [CaptureGapEvent] = []
    ) throws -> TranscriptionJob? {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let pending = store.pending, pending.id == pendingID else {
            throw ProbeError("That recording is no longer available.")
        }
        guard pending.usesPartStorage else {
            throw ProbeError("Only a durable part capture can be parked as transcription work.")
        }
        guard let captureSourceID = pending.captureSourceID else {
            throw ProbeError("The pending recording has no durable capture-source identity.")
        }
        guard let engine = pending.engine else {
            throw ProbeError("The pending recording has no frozen engine; it was not queued.")
        }
        let jobID = pending.transcriptionWorkID ?? StableIdentity.derived(
            namespace: "hootz.transcriptionWork.pending", seed: pending.id.uuidString
        )
        if let existing = transcriptionJobs.first(where: {
            $0.id == jobID || $0.sessionID == pending.id
        }) {
            // Defensive detach: job + pending coexisting should be
            // impossible (one transaction), but never leave the slot held.
            var updated = store
            updated.pending = nil
            try persist(updated, meetingRowsChanged: false)
            return existing
        }
        // Finalize an adopted crashed tail (no-op when the recorder already
        // finished): the writer commits the open part under its final name
        // only after flush+close, so recovery below sees committed parts
        // only. Throws while locked/unreadable — pending stays intact.
        let finisher = try CapturePartWriter(captureSourceID: captureSourceID.uuidString)
        _ = try finisher.finish(kind: .interruption)
        let recovery = try captureRecovery(for: pending)
        guard recovery.inprogressPart == nil, recovery.discardedTailBytes == 0 else {
            throw ProbeError("The recording's parts could not be finalized for queueing; they were kept.")
        }
        guard recovery.totalRecoveredFrames > 0 else { return nil }
        let pendingCursor = pending.transcribedSampleCount ?? 0
        guard pendingCursor >= 0, pendingCursor <= recovery.totalRecoveredFrames else {
            throw ProbeError("The recording's saved transcription position exceeds its verified audio; it was kept.")
        }
        let now = Date()
        let gaps = (pending.captureGaps ?? []) + additionalCaptureGaps
        let captureFailed = pending.hasCaptureFailure
            || additionalCaptureGaps.contains { $0.kind == .failure }
        let totalBytes = recovery.parts.reduce(Int64(0)) { $0 + Int64($1.byteCount) }
        let job = TranscriptionJob(
            id: jobID,
            sessionID: pending.id,
            sourceID: captureSourceID,
            occurrenceDate: pending.createdAt,
            engine: engine,
            state: captureFailed ? .failed : .queued,
            locator: TranscriptionAudioLocator(
                kind: .captureParts,
                captureSourceID: captureSourceID,
                byteCount: totalBytes,
                partCount: recovery.parts.count,
                totalFrames: recovery.totalRecoveredFrames
            ),
            sampleCursor: pendingCursor,
            partCursor: Self.partCursor(forGlobalSample: pendingCursor),
            totalSampleCount: recovery.totalRecoveredFrames,
            failure: captureFailed
                ? TranscriptionJobFailure(
                    kind: .captureFailed,
                    message: "The capture recorded a failure; its audio is kept for manual retry.",
                    at: now,
                    retryable: false
                )
                : nil,
            prepared: TranscriptionPreparedAudio(
                captureSourceID: captureSourceID,
                partCount: recovery.parts.count,
                totalFrames: recovery.totalRecoveredFrames,
                normalizedByteCount: totalBytes,
                sourceDecodedFrames: Int64(recovery.totalRecoveredFrames),
                sourceSampleRate: CapturePartStore.sampleRate,
                sourceChannels: 1
            ),
            transcriptLines: pending.transcribedLines,
            captureGaps: gaps.isEmpty ? nil : gaps,
            createdAt: now,
            updatedAt: now
        )
        var updated = store
        updated.pending = nil
        updated.transcriptionQueue = transcriptionJobs + [job]
        try persist(updated, meetingRowsChanged: false)
        return job
    }

    private static func partCursor(forGlobalSample sample: Int) -> TranscriptionPartCursor {
        let perPart = CapturePartStore.partFrameCount
        let clamped = max(0, sample)
        return TranscriptionPartCursor(
            partIndex: clamped / perPart + 1,
            sampleOffset: clamped % perPart
        )
    }

    /// Claims the highest-priority eligible job (capture-parts jobs before
    /// imports, oldest first within a class; `queued`, due `awaitingRetry`,
    /// or a `claimed` job whose lease has expired — the relaunch path) and
    /// returns it with its fresh `claimID`. The claim is persisted in the
    /// same envelope transaction before returning, so a crash after the
    /// claim cannot hand the job out twice; the lease is the recovery
    /// bound. Each claim counts as one attempt.
    func claimNextTranscriptionJob(
        now: Date = Date(),
        leaseDuration: TimeInterval = 900
    ) throws -> TranscriptionJob? {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var jobs = transcriptionJobs
        guard !jobs.isEmpty else { return nil }
        var chosen: Int?
        for (index, job) in jobs.enumerated() {
            let eligible: Bool
            switch job.state {
            case .queued:
                eligible = true
            case .awaitingRetry:
                eligible = (job.nextRetryAt ?? .distantPast) <= now
            case .claimed:
                // A claimed job with no recorded expiry cannot be told
                // apart from an expired one; reclaiming is the safe side.
                eligible = (job.leaseExpiresAt.map { $0 <= now } ?? true)
            case .failed, .completed, .cancelled:
                eligible = false
            }
            guard eligible else { continue }
            // Capture work outranks imports regardless of age; oldest wins
            // within each class.
            let rank = job.locator.kind == .captureParts ? 0 : 1
            if let current = chosen {
                let incumbent = jobs[current]
                let incumbentRank = incumbent.locator.kind == .captureParts ? 0 : 1
                if rank < incumbentRank
                    || (rank == incumbentRank && job.createdAt < incumbent.createdAt)
                    || (rank == incumbentRank && job.createdAt == incumbent.createdAt
                        && job.id.uuidString < incumbent.id.uuidString) {
                    chosen = index
                }
            } else {
                chosen = index
            }
        }
        guard let index = chosen else { return nil }
        var claimed = jobs[index]
        claimed.state = .claimed
        claimed.claimID = UUID()
        claimed.claimedAt = now
        claimed.leaseExpiresAt = now.addingTimeInterval(leaseDuration)
        claimed.nextRetryAt = nil
        claimed.attemptCount += 1
        claimed.updatedAt = now
        jobs[index] = claimed
        var updated = store
        updated.transcriptionQueue = jobs
        try persist(updated, meetingRowsChanged: false)
        return claimed
    }

    /// Advances a claimed job's cursor. The claim must still be current
    /// and the cursor monotonic (and within the known total), so a late
    /// result from a cancelled, reclaimed, or relaunched claim is rejected
    /// without touching stored state.
    func recordTranscriptionJobProgress(
        jobID: UUID, claimID: UUID, sampleCursor: Int
    ) throws -> TranscriptionJob {
        return try updateTranscriptionJob(jobID) { job in
            try Self.requireCurrentClaim(job, claimID: claimID)
            guard sampleCursor >= job.sampleCursor else {
                throw ProbeError("That transcription progress is stale.")
            }
            if let total = job.totalSampleCount, sampleCursor > total {
                throw ProbeError("That transcription progress exceeds the recorded audio.")
            }
            job.sampleCursor = sampleCursor
            if job.locator.kind == .captureParts {
                job.partCursor = Self.partCursor(forGlobalSample: sampleCursor)
            }
        }
    }

    /// Completes a claimed job, recording the meeting the worker produced.
    /// Rejected unless the claim is still the job's current claim.
    func finishTranscriptionJob(
        jobID: UUID, claimID: UUID, resultMeetingID: UUID
    ) throws -> TranscriptionJob {
        // Checkpoint payload is redundant only once the result meeting is
        // committed with a non-blank transcript; otherwise it stays intact.
        let resultMeeting = store.meetings.first(where: { $0.id == resultMeetingID })
        let resultMeetingHasText = resultMeeting?.passes.contains(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) ?? false
        return try updateTranscriptionJob(jobID) { job in
            try Self.requireCurrentClaim(job, claimID: claimID)
            job.state = .completed
            job.resultMeetingID = resultMeetingID
            job.failure = nil
            job.claimID = nil
            job.claimedAt = nil
            job.leaseExpiresAt = nil
            job.nextRetryAt = nil
            if resultMeetingHasText {
                job.transcriptLines = nil
                job.transcriptPasses = nil
                if Self.transcriptionJobCoverageIsComplete(job) {
                    job.coverageVerifiedAt = Date()
                }
            }
        }
    }

    /// Fails a claimed job with explicit detail: retryable failures park in
    /// `.awaitingRetry` until `retryAfter` (default one minute), terminal
    /// ones in `.failed`. Rejected unless the claim is still current.
    func failTranscriptionJob(
        jobID: UUID,
        claimID: UUID,
        kind: TranscriptionJobFailure.Kind,
        message: String,
        retryable: Bool,
        retryAfter: Date? = nil
    ) throws -> TranscriptionJob {
        return try updateTranscriptionJob(jobID) { job in
            try Self.requireCurrentClaim(job, claimID: claimID)
            let now = Date()
            job.failure = TranscriptionJobFailure(
                kind: kind, message: message, at: now, retryable: retryable
            )
            job.state = retryable ? .awaitingRetry : .failed
            job.nextRetryAt = retryable ? (retryAfter ?? now.addingTimeInterval(60)) : nil
            job.claimID = nil
            job.claimedAt = nil
            job.leaseExpiresAt = nil
        }
    }

    /// Manually requeues a failed or retry-due job. Queued jobs are returned
    /// unchanged; claimed/completed/cancelled jobs are refused (cancel or
    /// fail a claimed job first). The last failure detail is kept for
    /// diagnosis until the next claim/finish supersedes it.
    func retryTranscriptionJob(_ jobID: UUID) throws -> TranscriptionJob {
        let updated = try updateTranscriptionJob(jobID) { job in
            switch job.state {
            case .failed, .awaitingRetry:
                job.state = .queued
                job.nextRetryAt = nil
                job.claimID = nil
                job.claimedAt = nil
                job.leaseExpiresAt = nil
            case .queued:
                break
            case .claimed:
                throw ProbeError("That transcription job is claimed; fail or cancel it first.")
            case .completed, .cancelled:
                throw ProbeError("That transcription job is already finished.")
            }
        }
        // A user retry is a readiness signal: wake the scheduler now,
        // including when the foreground flag was cleared or the previous
        // loop was still unwinding, so the requeued job does not wait for
        // the next activation.
        wakeImportSchedulerForUserAction()
        return updated
    }

    /// Re-transcribes the audio of an existing job with `target` as a
    /// *brand-new, independent* work item. The source job — its state, its
    /// frozen engine, its checkpoints and the meeting it promoted — is never
    /// modified, so the result is a NEW meeting alongside the original
    /// (non-destructive), never an overwrite of the existing transcript.
    ///
    /// Audio is shared, never copied: the new job reuses the source job's
    /// `locator` and `prepared` verbatim, so both jobs address the identical
    /// immutable capture parts / import candidate and the same fingerprints.
    /// Import normalization is therefore not repeated. Because the parts
    /// directory (and, for imports, the staged original) is now referenced by
    /// two jobs, the existing cross-reference guard in
    /// `deleteTranscriptionJob` already keeps either job's delete from
    /// removing audio the other still needs — that guard is untouched.
    ///
    /// Re-transcribing while the source job is actively `.claimed` is
    /// ALLOWED: the new job is a separate work item reading immutable
    /// committed parts, so it can never disturb the running worker's claim,
    /// cursor, or checkpoints (the scheduler still serializes execution, one
    /// claim at a time).
    ///
    /// Deterministic identities make the call idempotent: job ID from
    /// `hootz.transcriptionWork.retranscribe` and a fresh session ID from
    /// `hootz.retranscribeSession`, both seeded with
    /// "`<source job ID>`:`<target engine raw value>`". Repeating the same
    /// selection returns the existing job unchanged (no duplicate work, no
    /// duplicate meeting); a different engine derives a different pair.
    /// Because the new job runs the same promotion path, it also runs the
    /// diarization pass: re-transcribing retained audio is how an older
    /// turn-less meeting gains speaker evidence without rewriting the
    /// original record or migrating the store.
    /// Throws when the source job is unknown or its audio is gone.
    func retranscribeJob(
        _ jobID: UUID, engine target: SpeechEngineKind
    ) throws -> TranscriptionJob? {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let source = transcriptionJobs.first(where: { $0.id == jobID }) else {
            throw ProbeError("That transcription job is no longer available.")
        }
        let seed = "\(jobID.uuidString):\(target.rawValue)"
        let newJobID = StableIdentity.derived(
            namespace: "hootz.transcriptionWork.retranscribe", seed: seed
        )
        // Idempotent replay: the (source job, engine) pair maps to exactly
        // one retranscription job, in any state, and is returned as-is.
        if let existing = transcriptionJobs.first(where: { $0.id == newJobID }) {
            return existing
        }
        guard Self.transcriptionJobHasAudio(source) else {
            throw ProbeError("This transcription no longer has audio to re-transcribe.")
        }
        let now = Date()
        let job = TranscriptionJob(
            id: newJobID,
            sessionID: StableIdentity.derived(
                namespace: "hootz.retranscribeSession", seed: seed
            ),
            sourceID: source.sourceID,
            occurrenceDate: source.occurrenceDate,
            engine: target,
            state: .queued,
            locator: source.locator,
            sampleCursor: 0,
            partCursor: nil,
            totalSampleCount: source.totalSampleCount ?? source.prepared?.totalFrames,
            prepared: source.prepared,
            transcriptLines: nil,
            transcriptPasses: nil,
            captureGaps: source.captureGaps,
            createdAt: now,
            updatedAt: now
        )
        var updated = store
        updated.transcriptionQueue = transcriptionJobs + [job]
        try persist(updated, meetingRowsChanged: false)
        // A user action is a readiness signal: wake the scheduler so the new
        // job is picked up without waiting for the next activation.
        wakeImportSchedulerForUserAction()
        return job
    }

    /// Cheap, read-only answer for the queue UI: true while `jobID`'s audio is
    /// still on disk (verified prepared parts, capture parts, or the staged
    /// import original). Purely derived — nothing is written or repaired.
    func hasAudioForRetranscription(_ jobID: UUID) -> Bool {
        guard let job = transcriptionJobs.first(where: { $0.id == jobID }) else { return false }
        return Self.transcriptionJobHasAudio(job)
    }

    /// The shared audio-existence rule behind `retranscribeJob` (which must
    /// refuse without audio) and `hasAudioForRetranscription` (which only
    /// gates the menu). "Has audio" means the exact parts the scheduler
    /// would decode still hold frames: the verified `prepared` scratch parts
    /// when present, otherwise the locator's capture parts or staged import
    /// file. The legacy `sample.caf` locator is never re-transcribable in
    /// this slice (its file is shared by the legacy path, not job-addressed).
    static func transcriptionJobHasAudio(_ job: TranscriptionJob) -> Bool {
        if let prepared = job.prepared,
           Self.partsDirectoryHasFrames(prepared.captureSourceID) {
            return true
        }
        switch job.locator.kind {
        case .captureParts:
            guard let captureSourceID = job.locator.captureSourceID else { return false }
            return Self.partsDirectoryHasFrames(captureSourceID)
        case .importedAudio:
            return Self.importCandidateFileExists(job.locator)
        case .sampleCaf:
            return false
        }
    }

    private static func partsDirectoryHasFrames(_ captureSourceID: UUID) -> Bool {
        guard let recovery = try? CapturePartStore.recover(
            captureSourceID: captureSourceID.uuidString
        ) else { return false }
        return recovery.totalRecoveredFrames > 0
    }

    private static func importCandidateFileExists(
        _ locator: TranscriptionAudioLocator
    ) -> Bool {
        guard let candidateID = locator.importCandidateID else { return false }
        let directory = AudioImportStore.defaultRootDirectory
            .appending(path: candidateID.uuidString, directoryHint: .isDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: directory.path, isDirectory: &isDirectory
        ), isDirectory.boolValue else { return false }
        let stagedFileName: String
        if let name = locator.stagedFileName {
            stagedFileName = name
        } else if let format = locator.format {
            stagedFileName = AudioImportStore.stagedFileName(for: format)
        } else {
            return false
        }
        return FileManager.default.fileExists(
            atPath: directory.appending(path: stagedFileName).path
        )
    }

    /// Deletes one *pending* transcription job (queued, awaiting retry,
    /// failed, or already cancelled) and the audio it owns, in the one order
    /// that can never leave a transcribable job behind:
    ///
    /// 1. ONE envelope persist drops the job row from
    ///    `transcriptionQueue`. After that commit no adoption, claim,
    ///    checkpoint, or promotion can address this job again — its
    ///    audio is unreferenced work, not pending work.
    /// 2. Only then are the job's own audio directories removed via
    ///    `removableAudioDirectories(for:)` +
    ///    `HootzStorageAccounting.removeDirectory`. A crash between the two
    ///    steps leaves an unreferenced directory that the 24-hour orphan
    ///    sweep reclaims, exactly like `deleteMeeting`.
    ///
    /// The row is removed rather than parked as `.cancelled` with
    /// `audioRemovedAt`: a cancelled row would still occupy the queue UI and
    /// keep claiming the directories in the orphan sweep's live-reference
    /// set, which is louder and less honest than "the job and its audio are
    /// gone". `.cancelled` already exists for jobs cancelled by *meeting*
    /// deletion, where the meeting row (not the queue row) is the surface.
    ///
    /// Refusals (no change at all): a `.claimed` job is refused because a
    /// worker holds the claim and may be reading those files; a `.completed`
    /// job is refused because Settings' "Remove audio for completed
    /// transcriptions" owns that cleanup. An absent job is an idempotent
    /// no-op (returns nil).
    ///
    /// Safety invariant: target directories come only from this job's own
    /// locator/prepared scratch, and any directory still referenced by
    /// another queue job, the live pending row, or a promoted meeting's
    /// capture source is excluded — one delete can never remove another
    /// job's audio.
    @discardableResult
    func deleteTranscriptionJob(_ jobID: UUID) throws -> TranscriptionJobDeletion? {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let job = transcriptionJobs.first(where: { $0.id == jobID }) else {
            return nil
        }
        switch job.state {
        case .claimed:
            throw ProbeError("Finish or wait for this transcription before deleting.")
        case .completed:
            throw ProbeError("Finished transcriptions keep their audio until you remove it in Settings.")
        case .queued, .awaitingRetry, .failed, .cancelled:
            break
        }
        let targets = removableAudioDirectories(for: job).filter {
            !isAudioDirectoryReferencedByAnotherRecord($0, excluding: jobID)
        }
        var updated = store
        updated.transcriptionQueue = transcriptionJobs.filter { $0.id != jobID }
        if let candidateID = job.locator.importCandidateID {
            // Durable tombstone in the same commit that drops the job: if
            // directory removal fails (or a leftover manifest survives), the
            // next adoption pass will not put this deleted import back in the
            // queue as a brand-new job.
            var retired = updated.retiredImportCandidateIDs ?? []
            if !retired.contains(candidateID) {
                retired.append(candidateID)
                retired.sort { $0.uuidString < $1.uuidString }
                updated.retiredImportCandidateIDs = retired
            }
        }
        try persist(updated, meetingRowsChanged: false)
        var freed: Int64 = 0
        var failures: [String] = []
        for url in targets {
            switch HootzStorageAccounting.removeDirectory(at: url) {
            case .removed(let bytes):
                freed += bytes
            case .absent:
                break
            case .failed(let message):
                failures.append("\(url.lastPathComponent): \(message)")
            }
        }
        scheduleStorageRefresh()
        return TranscriptionJobDeletion(
            jobID: jobID,
            removedAudioByteCount: freed,
            audioRemovalFailures: failures
        )
    }

    /// True when a capture-parts directory is still owned by something other
    /// than `jobID`: another queue job, the live pending row, or a meeting
    /// promoted from a capture source. Used to exclude shared directories
    /// from a pending-job delete (defensive: identities are unique, but a
    /// delete must never take another record's audio).
    private func isAudioDirectoryReferencedByAnotherRecord(
        _ url: URL, excluding jobID: UUID
    ) -> Bool {
        if let captureSourceID = store.pending?.captureSourceID,
           let pendingURL = try? CapturePartStore.partsDirectory(
                for: captureSourceID.uuidString
           ),
           pendingURL == url {
            return true
        }
        for meeting in store.meetings {
            guard let captureSourceID = meeting.captureSourceID,
                  let meetingURL = try? CapturePartStore.partsDirectory(
                    for: captureSourceID.uuidString
                  ) else { continue }
            if meetingURL == url { return true }
        }
        for other in transcriptionJobs where other.id != jobID {
            if removableAudioDirectories(for: other).contains(url) { return true }
        }
        return false
    }

    /// A re-transcribe job reuses another job's audio (same captureSourceID /
    /// importCandidateID). Deleting audio a sibling job still owns would orphan
    /// the re-transcribe, so completion cleanup and meeting deletion skip any
    /// directory another not-yet-cleaned job still references.
    private func isAudioDirectoryNeededByOtherJob(
        _ url: URL,
        excluding jobID: UUID,
        autoRetiring: Bool = false
    ) -> Bool {
        transcriptionJobs.contains { other in
            guard other.id != jobID, other.audioRemovedAt == nil,
                  removableAudioDirectories(for: other).contains(url) else { return false }
            if autoRetiring {
                // Another job that is itself verified-complete and auto-retirable
                // will retire in this same pass; only a job that still needs the
                // audio (active/failed, retained, or legacy) blocks removal.
                return !isVerifiedCompletedAudioJob(other, automatic: true)
            }
            return true
        }
    }

    /// Cancels a job in any non-terminal state, invalidating its claim so a
    /// late result presenting the old `claimID` is rejected. Idempotent for
    /// an already-cancelled job; a completed job cannot be cancelled.
    func cancelTranscriptionJob(_ jobID: UUID) throws -> TranscriptionJob {
        guard let existing = transcriptionJobs.first(where: { $0.id == jobID }) else {
            throw ProbeError("That transcription job is no longer available.")
        }
        if existing.state == .cancelled { return existing }
        guard existing.state != .completed else {
            throw ProbeError("That transcription job is already completed.")
        }
        return try updateTranscriptionJob(jobID) { job in
            job.state = .cancelled
            job.claimID = nil
            job.claimedAt = nil
            job.leaseExpiresAt = nil
            job.nextRetryAt = nil
        }
    }

    private static func requireCurrentClaim(
        _ job: TranscriptionJob, claimID: UUID
    ) throws {
        guard job.state == .claimed, job.claimID == claimID else {
            throw ProbeError("That transcription claim is no longer current.")
        }
    }

    /// True only when the job's persisted cursor reached the end of its known
    /// audio timeline. A nil/zero total is not proof of coverage. Used to
    /// stamp durable verification and to gate automatic audio retirement;
    /// "some words returned" is never treated as whole-recording success.
    static func transcriptionJobCoverageIsComplete(_ job: TranscriptionJob) -> Bool {
        let total = TranscriptionCatchUpEstimator.totalFrames(for: job)
            ?? (job.locator.kind == .captureParts ? job.locator.totalFrames : nil)
        guard let total, total > 0 else { return false }
        return job.sampleCursor >= total
    }

    /// Applies one job transition and persists it as a single envelope
    /// delta. A throwing transition persists nothing.
    private func updateTranscriptionJob(
        _ jobID: UUID,
        _ transform: (inout TranscriptionJob) throws -> Void
    ) throws -> TranscriptionJob {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var jobs = transcriptionJobs
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            throw ProbeError("That transcription job is no longer available.")
        }
        try transform(&jobs[index])
        jobs[index].updatedAt = Date()
        var updated = store
        updated.transcriptionQueue = jobs
        try persist(updated, meetingRowsChanged: false)
        return jobs[index]
    }

    /// Persists a job's verified prepared audio (normalization output)
    /// under its current claim, and sets the known total frame count the
    /// cursor is validated against. The original locator is retained
    /// unchanged. Refused if audio was already prepared — a prepared
    /// source is never silently replaced.
    func setPreparedTranscriptionAudio(
        jobID: UUID, claimID: UUID, prepared: TranscriptionPreparedAudio
    ) throws -> TranscriptionJob {
        return try updateTranscriptionJob(jobID) { job in
            try Self.requireCurrentClaim(job, claimID: claimID)
            guard job.prepared == nil else {
                throw ProbeError("That transcription job already has prepared audio.")
            }
            job.prepared = prepared
            job.totalSampleCount = prepared.totalFrames
        }
    }

    /// Checkpoints one successful unit of work — cursor advance plus any
    /// transcript lines/pass fragment produced by that unit — in a single
    /// persist. The claim and the monotonic cursor are revalidated against
    /// the fresh store inside the transaction, so a result produced after
    /// cancellation, reclaim, or relaunch is rejected whole (cursor and
    /// text together, never one without the other).
    func recordTranscriptionJobCheckpoint(
        jobID: UUID,
        claimID: UUID,
        sampleCursor: Int,
        transcriptLines: [String]? = nil,
        transcriptPass: MeetingTranscriptPass? = nil,
        processingSeconds: Double = 0
    ) throws -> TranscriptionJob {
        return try updateTranscriptionJob(jobID) { job in
            try Self.requireCurrentClaim(job, claimID: claimID)
            guard sampleCursor >= job.sampleCursor else {
                throw ProbeError("That transcription progress is stale.")
            }
            if let total = job.totalSampleCount, sampleCursor > total {
                throw ProbeError("That transcription progress exceeds the prepared audio.")
            }
            if let transcriptLines, !transcriptLines.isEmpty {
                job.transcriptLines = (job.transcriptLines ?? []) + transcriptLines
            }
            if let transcriptPass {
                job.transcriptPasses = (job.transcriptPasses ?? []) + [transcriptPass]
            }
            let previousCursor = job.sampleCursor
            let previousSeconds = job.processingSeconds ?? 0
            job.processingSeconds = previousSeconds + max(0, processingSeconds)
            job.sampleCursor = sampleCursor
            // U5: remember the rate this unit actually achieved. Only a real
            // frame advance over real wall time replaces the stored value, so
            // a resumed or aborted unit can never lower/raise it falsely.
            if let recent = TranscriptionCatchUpEstimator.unitRate(
                framesAdvanced: sampleCursor - previousCursor,
                processingSeconds: (job.processingSeconds ?? 0) - previousSeconds
            ) {
                job.measuredAudioSecondsPerProcessingSecond = recent
            }
            if job.prepared != nil || job.locator.kind == .captureParts {
                job.partCursor = Self.partCursor(forGlobalSample: sampleCursor)
            }
        }
    }

    /// Releases a claim without failure (suspension/capture priority):
    /// the job returns to `queued` with its cursor and checkpointed
    /// transcript intact, ready to be claimed again. Rejected unless the
    /// claim is still current.
    func releaseTranscriptionClaim(jobID: UUID, claimID: UUID) throws -> TranscriptionJob {
        return try updateTranscriptionJob(jobID) { job in
            try Self.requireCurrentClaim(job, claimID: claimID)
            job.state = .queued
            job.claimID = nil
            job.claimedAt = nil
            job.leaseExpiresAt = nil
            job.nextRetryAt = nil
        }
    }

    /// Promotes a usable result into exactly one `MeetingRecord` keyed by
    /// the job's session ID and marks the job completed with
    /// `resultMeetingID` — in the same single persistence, so a crash
    /// lands either before both or after both, never with a meeting whose
    /// job is still claimed (or vice versa). Replaying a promotion against
    /// an already-present meeting completes the job without duplicating
    /// the record. The prepared parts and the import original are kept
    /// (retention/cleanup is C7); no summary work starts here.
    ///
    /// `speakerAssignments` are the actual diarizer clusters for this
    /// transcript, aligned to segment ids by `SpeakerTurnAlignment`; they are
    /// stored as anonymous turns in this same transaction. `speakerDiarization`
    /// is the durable outcome (including an honest note when the pass produced
    /// no turns). An empty assignment list writes no `speakerTurns` key, never
    /// a fabricated label. The turn count is taken from what is actually
    /// stored, so the evidence cannot disagree with the meeting.
    ///
    /// Meetings completed by an earlier build without turns can recover them
    /// from retained audio through `retranscribeJob`: that creates a new,
    /// independent job/meeting through this same promotion. No in-place
    /// migration rewrites an existing transcript.
    func promoteTranscriptionJobResult(
        jobID: UUID,
        claimID: UUID,
        passes: [MeetingTranscriptPass],
        speakerAssignments: [SpeakerClusterAssignment] = [],
        speakerDiarization: SpeakerDiarizationEvidence? = nil
    ) throws -> MeetingRecord {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard passes.contains(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            throw ProbeError("No speech was recognized.")
        }
        let turns = Self.storedSpeakerTurns(from: speakerAssignments)
        let evidence = Self.storedSpeakerDiarization(speakerDiarization, turns: turns)
        var updated = store
        var jobs = transcriptionJobs
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            throw ProbeError("That transcription job is no longer available.")
        }
        var job = jobs[index]
        try Self.requireCurrentClaim(job, claimID: claimID)
        let coverageComplete = Self.transcriptionJobCoverageIsComplete(job)
        let existingMeeting = updated.meetings.first(where: { $0.id == job.sessionID })
        let existingMeetingHasText = existingMeeting?.passes.contains(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) ?? false
        if let existing = updated.meetings.first(where: { $0.id == job.sessionID }) {
            job.state = .completed
            job.resultMeetingID = existing.id
            job.failure = nil
            job.claimID = nil
            job.claimedAt = nil
            job.leaseExpiresAt = nil
            job.nextRetryAt = nil
            job.updatedAt = Date()
            // Meeting is committed with text: checkpoint payload is
            // redundant and is cleared in the same transaction.
            if existingMeetingHasText {
                job.transcriptLines = nil
                job.transcriptPasses = nil
                if coverageComplete { job.coverageVerifiedAt = Date() }
            }
            jobs[index] = job
            updated.transcriptionQueue = jobs
            try persist(updated)
            refreshDayRecapsIfNeeded()
            if existingMeetingHasText {
                wakePostTranscriptionWork()
                retireAutoEligibleCompletedAudio()
                DownstreamService.noteCommitted(existing)
            }
            return existing
        }
        let meeting = MeetingRecord(
            id: job.sessionID,
            title: "Meeting \(job.occurrenceDate.formatted(date: .abbreviated, time: .shortened))",
            createdAt: job.occurrenceDate,
            passes: passes,
            captureSourceID: job.prepared?.captureSourceID,
            captureGaps: job.captureGaps,
            speakerTurns: turns,
            speakerDiarization: evidence
        )
        updated.meetings.append(meeting)
        job.state = .completed
        job.resultMeetingID = meeting.id
        job.failure = nil
        job.claimID = nil
        job.claimedAt = nil
        job.leaseExpiresAt = nil
        job.nextRetryAt = nil
        job.updatedAt = Date()
        // Safe cleanup: the transcript lives in the committed meeting row of
        // this same transaction, so the per-window/per-part checkpoint copy
        // on the job is redundant. Coverage proof is persisted alongside it.
        job.transcriptLines = nil
        job.transcriptPasses = nil
        if coverageComplete { job.coverageVerifiedAt = Date() }
        jobs[index] = job
        updated.transcriptionQueue = jobs
        #if PERSONAL_BETA
        // Durable post-transcription summary/title work commits atomically
        // with the meeting; a crash or model miss resumes it later.
        Self.enqueuePostTranscriptionWork(for: meeting.id, in: &updated)
        #endif
        let affectedRecapDays = Set(DayRecapPlanner.dayKeys(in: [meeting], calendar: .current))
        Self.invalidatingRecaps(forDayKeys: affectedRecapDays, in: &updated)
        try persist(updated)
        // M4: a late import backfills its own day off-main; only its affected
        // day(s) were invalidated in the source commit.
        scheduleEditedDayRecapRefresh(dayKeys: affectedRecapDays)
        wakePostTranscriptionWork()
        retireAutoEligibleCompletedAudio()
        DownstreamService.noteCommitted(meeting)
        return meeting
    }

    /// Returns claims abandoned by a dead process to `queued` (no failure
    /// recorded; checkpointed cursor/text survive on the job): expired
    /// leases, and claims stamped before this process started. Claims
    /// made by this process are never touched. Persisted once when
    /// anything changed; a no-op otherwise.
    func recoverAbandonedTranscriptionClaims(now: Date = Date()) {
        guard storageReady else { return }
        var jobs = transcriptionJobs
        var changed = false
        for index in jobs.indices where jobs[index].state == .claimed {
            let leaseExpired = (jobs[index].leaseExpiresAt.map { $0 <= now } ?? true)
            let fromBeforeProcess = (jobs[index].claimedAt ?? .distantPast) < Self.processStartDate
            guard leaseExpired || fromBeforeProcess else { continue }
            jobs[index].state = .queued
            jobs[index].claimID = nil
            jobs[index].claimedAt = nil
            jobs[index].leaseExpiresAt = nil
            jobs[index].nextRetryAt = nil
            jobs[index].updatedAt = now
            changed = true
        }
        guard changed else { return }
        var updated = store
        updated.transcriptionQueue = jobs
        try? persist(updated, meetingRowsChanged: false)
    }

    // MARK: - C5 transcription scheduler (single foreground loop)
    //
    // One scheduler task per SpeechProbe drives the queued jobs, imports
    // and capture-parts alike: claim (capture first) → normalize imports
    // if unprepared → transcribe prepared parts with the job's frozen
    // engine → checkpoint per window/part → promote one meeting. Capture
    // has priority twice over: `start()` suspends the loop synchronously
    // (a new recording never waits behind a job or a stale claim), and
    // detached capture jobs claim ahead of imports. Deactivation suspends
    // cooperatively; suspension always releases the claim without failure
    // so durable checkpoints resume on the next activation. The scheduler
    // deliberately does not set `working`/`busy` (that would block/
    // misreport capture controls). Legacy sample.caf jobs do not exist yet
    // (separate handoff); unknown locators are released untouched.

    private static let processStartDate = Date()
    private let importNormalizer = AudioImportNormalizer()
    private var importSchedulerTask: Task<Void, Never>?
    private var importSchedulerForeground = false
    /// A wake requested while the scheduler task was still unwinding: the
    /// defer below observes it and starts one fresh pass instead of losing
    /// the retry/adoption signal.
    private var importSchedulerWakePending = false
    /// Durable post-transcription summary/title foreground worker.
    private var postTranscriptionTask: Task<Void, Never>?
    private var postTranscriptionWakePending = false
    private var manualMeetingSummaryInProgress = false
    /// One-shot wake for retry-due jobs / post-transcription work, so an
    /// `.awaitingRetry` job or backed-off summary does not wait for the next
    /// app activation.
    private var retryWakeTask: Task<Void, Never>?
    /// Status surface for the future C6 queue display.
    private(set) var importSchedulerRunning = false
    /// The queued job whose speaker pass is actually running right now, or
    /// nil. Set only around real diarization work and cleared in a defer, so
    /// cancellation can never leave it stuck. Read-only for the queue UI to
    /// say "Identifying speakers" instead of "Transcribing" at 100%.
    private(set) var speakerDiarizationJobID: UUID?
    /// Fraction of the frozen audio timeline the running diarization pass has
    /// covered (0…1), or nil when no pass is running. Only ever set from a
    /// chunk that really finished, so the queue can show honest progress
    /// instead of an apparent hang.
    private(set) var speakerDiarizationProgress: Double?

    // MARK: U5 user-controlled catch-up

    /// The user's explicit catch-up choice. Persisted so a deliberate pause
    /// survives relaunch; absent in a fresh install or an older build, which
    /// decodes as "not paused" — exactly the previous behaviour. This gates
    /// only the queue: recording never waits on it.
    private(set) var catchUpPaused = SpeechProbe.storedCatchUpPaused()
    private static let catchUpPausedKey = "hootz.catchUpPaused"

    private static func storedCatchUpPaused() -> Bool {
        UserDefaults.standard.bool(forKey: catchUpPausedKey)
    }

    /// True only while the queue's own foreground flag is on, the app is
    /// active and the user has not paused — i.e. the same conditions the claim
    /// loop itself uses, so the control can never claim it is running when it
    /// is not.
    var catchUpActive: Bool {
        !catchUpPaused && importSchedulerForeground
            && UIApplication.shared.applicationState == .active
    }

    /// U5 "Pause catch-up": stops the existing claim loop cooperatively. The
    /// claimed job is released without failure with its checkpointed cursor
    /// and transcript intact; no new job is claimed. Capture is untouched.
    func pauseCatchUp() {
        setCatchUpPaused(true)
    }

    /// U5 "Resume catch-up now": clears a user pause (persisted) and starts the
    /// very same foreground loop activation uses. A recording in progress is
    /// not interrupted — the loop simply yields to it exactly as before.
    func resumeCatchUpNow() {
        setCatchUpPaused(false)
        guard UIApplication.shared.applicationState == .active else { return }
        importSchedulerForeground = true
        wakePostTranscriptionWork()
        scheduleImportScheduler()
    }

    private func setCatchUpPaused(_ paused: Bool) {
        guard paused != catchUpPaused else { return }
        catchUpPaused = paused
        UserDefaults.standard.set(paused, forKey: Self.catchUpPausedKey)
        if paused {
            importSchedulerForeground = false
            cancelRetryWake()
            suspendImportScheduler()
        } else if UIApplication.shared.applicationState == .active {
            importSchedulerForeground = true
            wakePostTranscriptionWork()
            scheduleImportScheduler()
        }
    }

    private enum ImportJobOutcome {
        case completed
        case failed
        case suspended
        case stale
    }

    private enum ImportJobSignal: Error {
        case staleClaim
        case invalidLocator
    }

    private var canRunImportScheduler: Bool {
        !catchUpPaused
            && importSchedulerForeground
            && UIApplication.shared.applicationState == .active
            && !recording && !working && !startingCapture
    }

    func scheduleImportScheduler() {
        guard storageReady, !catchUpPaused else { return }
        guard importSchedulerTask == nil else {
            // Retry/adoption/stop arrived while the loop was still returning;
            // remember the signal so the defer can run one more pass.
            importSchedulerWakePending = true
            return
        }
        importSchedulerTask = Task { await runImportScheduler() }
    }

    private func suspendImportScheduler() {
        cancelRetryWake()
        importSchedulerTask?.cancel()
    }

    private func runImportScheduler() async {
        importSchedulerRunning = true
        defer {
            importSchedulerRunning = false
            let wakePending = importSchedulerWakePending
            importSchedulerWakePending = false
            importSchedulerTask = nil
            // A capture start that then failed (permission denied, engine
            // error) or a retry tapped while this task was unwinding used to
            // lose its reschedule because the task was still non-nil. If the
            // loop was cancelled or a wake was requested and the loop is
            // otherwise runnable, restart once here; normal exits (drained,
            // gated, deactivated, recording) do not spin.
            if (Task.isCancelled || wakePending), importSchedulerForeground,
               !catchUpPaused,
               UIApplication.shared.applicationState == .active,
               !recording, !working, !startingCapture {
                scheduleImportScheduler()
            }
            scheduleRetryWakeIfNeeded()
        }
        // Dead-process claims return to queued before anything is claimed;
        // leases alone would strand them for up to the claim duration.
        recoverAbandonedTranscriptionClaims()
        // U5 "cover everything": while the loop is active it claims the whole
        // backlog — capture jobs before imports, oldest first — until nothing
        // is eligible. Deliberately no silence-skipping, chapter/silence
        // collapsing or re-transcription of already-done windows is added here:
        // those are accuracy decisions for a later gate, and dropping audio
        // from the clock is exactly what U5 forbids. Coverage is achieved by
        // draining, and the catch-up estimate moves as each cursor advances.
        while true {
            if Task.isCancelled { return }
            guard canRunImportScheduler else { return }
            let claimed: TranscriptionJob
            do {
                guard let next = try claimNextTranscriptionJob() else { return }
                claimed = next
            } catch {
                // Stale envelope / storage unavailable: the next
                // activation, adoption, or stop trigger retries.
                return
            }
            switch await processClaimedJob(claimed) {
            case .completed, .failed:
                continue
            case .suspended, .stale:
                return
            }
        }
    }

    // MARK: - Retry wake + durable post-transcription worker

    /// Explicit user wake (retry/re-transcribe): foreground-gate, cancel any
    /// pending backoff timer, and kick both loops if the app is active.
    private func wakeImportSchedulerForUserAction() {
        guard storageReady else { return }
        cancelRetryWake()
        if UIApplication.shared.applicationState == .active, !catchUpPaused {
            importSchedulerForeground = true
        }
        wakePostTranscriptionWork()
        if importSchedulerForeground, !catchUpPaused {
            scheduleImportScheduler()
        }
    }

    private func cancelRetryWake() {
        retryWakeTask?.cancel()
        retryWakeTask = nil
    }

    /// Schedules one one-shot wake for the earliest ducked `.awaitingRetry`
    /// job, parked claim lease, or backed-off post-transcription work.
    /// Non-runnable states (background, recording, paused) cancel the timer;
    /// their own resume/stop paths wake the workers instead.
    private func scheduleRetryWakeIfNeeded() {
        cancelRetryWake()
        guard storageReady,
              UIApplication.shared.applicationState == .active,
              !recording, !working, !startingCapture else { return }
        let now = Date()
        var earliest: Date?
        if importSchedulerForeground, !catchUpPaused {
            for job in transcriptionJobs {
                switch job.state {
                case .awaitingRetry:
                    let due = max(job.nextRetryAt ?? now, now)
                    if earliest == nil || due < earliest! { earliest = due }
                case .claimed:
                    // Expired/reclaimed leases are normally recovered before
                    // the loop; an expired claim still gets a wake so a
                    // stranded lease cannot sit until next activation.
                    if let lease = job.leaseExpiresAt, lease <= now.addingTimeInterval(1) {
                        earliest = now
                    }
                case .queued, .failed, .completed, .cancelled:
                    break
                }
            }
        }
        if !manualMeetingSummaryInProgress {
            for work in store.postTranscriptionWork ?? [] {
                let due = max(work.nextRetryAt ?? now, now)
                if earliest == nil || due < earliest! { earliest = due }
            }
        }
        guard let earliest else { return }
        let delay = max(0.05, min(earliest.timeIntervalSince(now), 3600))
        retryWakeTask = Task { @MainActor [weak self] in
            let nanos = UInt64(delay * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled, let self else { return }
            self.retryWakeTask = nil
            guard self.storageReady,
                  UIApplication.shared.applicationState == .active,
                  !self.recording, !self.working, !self.startingCapture else { return }
            self.wakePostTranscriptionWork()
            if self.importSchedulerForeground, !self.catchUpPaused {
                self.scheduleImportScheduler()
            }
            self.scheduleRetryWakeIfNeeded()
        }
    }

    /// Adds (idempotently) durable summary/title work for a newly committed
    /// meeting, in the same library write as its transcript. Only for builds
    /// that have the reasoning engine (`PERSONAL_BETA`).
    #if PERSONAL_BETA
    private static func enqueuePostTranscriptionWork(
        for meetingID: UUID,
        in store: inout MeetingStore,
        now: Date = Date()
    ) {
        guard let meeting = store.meetings.first(where: { $0.id == meetingID }),
              meeting.passes.contains(where: {
                  !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return }
        let existingSummary = meeting.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard existingSummary.isEmpty else { return }
        var work = store.postTranscriptionWork ?? []
        guard !work.contains(where: { $0.meetingID == meetingID }) else { return }
        work.append(PostTranscriptionWork(
            meetingID: meetingID, createdAt: now, updatedAt: now
        ))
        store.postTranscriptionWork = work
    }
    #endif

    private var canRunPostTranscriptionWork: Bool {
        storageReady
            && UIApplication.shared.applicationState == .active
            && !recording && !working && !startingCapture
            && !manualMeetingSummaryInProgress
    }

    /// A tap takes priority over queued automatic summaries. The existing
    /// cancellation and transcript-signature guards prevent a late auto-save.
    func beginManualMeetingSummary() -> Bool {
        guard !manualMeetingSummaryInProgress else { return false }
        manualMeetingSummaryInProgress = true
        postTranscriptionTask?.cancel()
        scheduleRetryWakeIfNeeded()
        return true
    }

    func endManualMeetingSummary() {
        manualMeetingSummaryInProgress = false
        wakePostTranscriptionWork()
        scheduleRetryWakeIfNeeded()
    }

    private func nextEligiblePostTranscriptionWork(now: Date = Date()) -> PostTranscriptionWork? {
        (store.postTranscriptionWork ?? [])
            .filter { ($0.nextRetryAt ?? .distantPast) <= now }
            .min {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.meetingID.uuidString < $1.meetingID.uuidString
            }
    }

    /// Starts/resumes the durable post-transcription worker when the app is
    /// active and not recording or busy. Safe to call repeatedly.
    func wakePostTranscriptionWork() {
        #if PERSONAL_BETA
        guard storageReady else { return }
        if postTranscriptionTask != nil {
            postTranscriptionWakePending = true
            return
        }
        guard canRunPostTranscriptionWork else { return }
        guard nextEligiblePostTranscriptionWork() != nil else {
            scheduleRetryWakeIfNeeded()
            return
        }
        postTranscriptionTask = Task { await runPostTranscriptionWork() }
        #endif
    }

    #if PERSONAL_BETA
    private func runPostTranscriptionWork() async {
        defer {
            postTranscriptionTask = nil
            let wake = postTranscriptionWakePending
            postTranscriptionWakePending = false
            if wake, canRunPostTranscriptionWork,
               nextEligiblePostTranscriptionWork() != nil {
                wakePostTranscriptionWork()
            }
            scheduleRetryWakeIfNeeded()
        }
        while true {
            if Task.isCancelled { return }
            guard canRunPostTranscriptionWork else { return }
            guard let work = nextEligiblePostTranscriptionWork() else { return }
            // A persistence failure or cancellation stops this loop instead
            // of spinning on a work item whose state could not be saved.
            let canContinue = await processPostTranscriptionWork(work)
            guard canContinue else { return }
        }
    }

    /// Persists the pre-call attempt/backoff state, then runs the existing
    /// grounded `summarizeMeeting` (which also performs the guarded
    /// auto-title). Success removes the durable work item; failure leaves it
    /// for the timed retry. A cancelled call is made immediately due again
    /// for the next foreground resume. Returns false when the loop should
    /// stop (cancelled or a state write failed).
    private func processPostTranscriptionWork(_ work: PostTranscriptionWork) async -> Bool {
        guard let meeting = store.meetings.first(where: { $0.id == work.meetingID }) else {
            return removePostTranscriptionWork(work.meetingID)
        }
        let trimmedSummary = meeting.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hadSummary = !trimmedSummary.isEmpty
        // Work created only once per transcript commit. If the user already
        // summarized the meeting before this worker ran (attempts == 0), do
        // not overwrite their fresh summary; just retire the pending item.
        if hadSummary, work.attempts == 0 {
            return removePostTranscriptionWork(work.meetingID)
        }
        let now = Date()
        let attempt = work.attempts + 1
        var attempted = work
        attempted.attempts = attempt
        attempted.lastAttemptAt = now
        attempted.nextRetryAt = now.addingTimeInterval(Self.postTranscriptionRetryDelay(attempt: attempt))
        attempted.updatedAt = now
        guard updatePostTranscriptionWork(attempted) else { return false }

        _ = await summarizeMeeting(work.meetingID)

        if Task.isCancelled {
            var due = work
            due.nextRetryAt = Date()
            due.updatedAt = Date()
            _ = updatePostTranscriptionWork(due)
            return false
        }
        guard storageReady, let after = store.meetings.first(where: { $0.id == work.meetingID }) else {
            return removePostTranscriptionWork(work.meetingID)
        }
        let afterSummary = after.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !afterSummary.isEmpty else {
            // No grounded summary was saved yet (model unavailable, busy,
            // partial result): keep the item for its backed-off retry.
            return true
        }
        let titleIsDefault = MeetingSummarizer.isDefaultTitle(after.title, for: after)
        let titleCouldBeGenerated = MeetingSummarizer.canTitle(from: afterSummary)
        // One retry is allowed after a saved summary whose auto-title is
        // still the untouched default (e.g. title pass failed transiently).
        if titleIsDefault, titleCouldBeGenerated, attempt < 2 {
            return true
        }
        return removePostTranscriptionWork(work.meetingID)
    }

    private static func postTranscriptionRetryDelay(attempt: Int) -> TimeInterval {
        let exponent = Double(max(0, min(attempt - 1, 10)))
        return min(30 * 60, 30 * pow(2, exponent))
    }

    private func updatePostTranscriptionWork(_ work: PostTranscriptionWork) -> Bool {
        guard var list = store.postTranscriptionWork,
              let index = list.firstIndex(where: { $0.meetingID == work.meetingID }) else {
            return false
        }
        list[index] = work
        var updated = store
        updated.postTranscriptionWork = list.isEmpty ? nil : list
        do {
            try persist(updated, meetingRowsChanged: false)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func removePostTranscriptionWork(_ meetingID: UUID) -> Bool {
        guard var list = store.postTranscriptionWork,
              let index = list.firstIndex(where: { $0.meetingID == meetingID }) else { return true }
        list.remove(at: index)
        var updated = store
        updated.postTranscriptionWork = list.isEmpty ? nil : list
        do {
            try persist(updated, meetingRowsChanged: false)
            return true
        } catch {
            return false
        }
    }
    #endif

    private func currentTranscriptionJob(_ jobID: UUID) -> TranscriptionJob? {
        transcriptionJobs.first(where: { $0.id == jobID })
    }

    private func processClaimedJob(_ claimedJob: TranscriptionJob) async -> ImportJobOutcome {
        let jobID = claimedJob.id
        guard let claimID = claimedJob.claimID,
              let job = currentTranscriptionJob(jobID),
              job.claimID == claimID else { return .stale }
        // One runner for both kinds: imports normalize on demand below,
        // capture-parts jobs arrive prepared from the handoff. Anything
        // else (e.g. a future sample.caf locator) is released untouched.
        guard job.locator.kind == .importedAudio
            || job.locator.kind == .captureParts
            || job.locator.importCandidateID != nil else {
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        }
        let prepared: TranscriptionPreparedAudio
        do {
            prepared = try await ensurePreparedAudio(job: job, claimID: claimID)
        } catch let error as ImportNormalizationError {
            return handleNormalizerFailure(error, jobID: jobID, claimID: claimID)
        } catch let signal as ImportJobSignal {
            switch signal {
            case .staleClaim:
                return .stale
            case .invalidLocator:
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: .audioMissing,
                    message: "The job has no complete import locator (candidate, fingerprint, byte count); its original was kept.",
                    retryable: false
                )
            }
        } catch is CancellationError {
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        } catch {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                message: error.localizedDescription, retryable: true,
                retryAfter: Date().addingTimeInterval(300)
            )
        }
        // Re-read against the fresh store after the normalization await:
        // the prepared audio is only usable under the still-current claim.
        guard let freshJob = currentTranscriptionJob(jobID), freshJob.claimID == claimID else {
            return .stale
        }
        guard canRunImportScheduler else {
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        }
        let recovery: CaptureRecovery
        do {
            recovery = try CapturePartStore.recover(
                captureSourceID: prepared.captureSourceID.uuidString
            )
        } catch {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .audioMissing,
                message: "Prepared import audio could not be read: \(error.localizedDescription)",
                retryable: true, retryAfter: Date().addingTimeInterval(300)
            )
        }
        guard !recovery.parts.isEmpty,
              recovery.inprogressPart == nil,
              recovery.discardedTailBytes == 0,
              recovery.parts.allSatisfy({ $0.isCommitted && $0.strayTailBytes == 0 }),
              recovery.totalRecoveredFrames == prepared.totalFrames else {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .audioMissing,
                message: "Prepared import audio is missing or unreadable; the original was kept.",
                retryable: false
            )
        }
        switch freshJob.engine {
        case .appleEnglish, .appleMandarin:
            return await processAppleImportJob(
                jobID: jobID, claimID: claimID, engine: freshJob.engine,
                prepared: prepared, recovery: recovery
            )
        case .polyglotLion:
            return await processPolyglotImportJob(
                jobID: jobID, claimID: claimID, prepared: prepared, recovery: recovery
            )
        case .parakeetUltra:
            return await processParakeetUltraImportJob(
                jobID: jobID, claimID: claimID, prepared: prepared, recovery: recovery
            )
        }
    }

    /// Returns the job's prepared audio, normalizing first when needed.
    /// Throws `ImportNormalizationError` from the normalizer,
    /// `ImportJobSignal` for stale-claim/invalid-locator outcomes, or
    /// `CancellationError` when the scheduler itself was suspended.
    private func ensurePreparedAudio(
        job: TranscriptionJob, claimID: UUID
    ) async throws -> TranscriptionPreparedAudio {
        if let prepared = job.prepared { return prepared }
        if job.locator.kind == .captureParts {
            // Parked capture jobs arrive prepared; this only rebuilds the
            // same record from the locator for a job persisted without one.
            guard let sourceID = job.locator.captureSourceID,
                  let totalFrames = job.locator.totalFrames,
                  let partCount = job.locator.partCount else {
                throw ImportJobSignal.invalidLocator
            }
            let prepared = TranscriptionPreparedAudio(
                captureSourceID: sourceID,
                partCount: partCount,
                totalFrames: totalFrames,
                normalizedByteCount: job.locator.byteCount ?? Int64(totalFrames * CapturePartStore.bytesPerFrame),
                sourceDecodedFrames: Int64(totalFrames),
                sourceSampleRate: CapturePartStore.sampleRate,
                sourceChannels: 1
            )
            do {
                _ = try setPreparedTranscriptionAudio(jobID: job.id, claimID: claimID, prepared: prepared)
            } catch {
                throw ImportJobSignal.staleClaim
            }
            return prepared
        }
        guard job.locator.kind == .importedAudio,
              let candidateID = job.locator.importCandidateID,
              let fingerprint = job.locator.fingerprint,
              let byteCount = job.locator.byteCount else {
            throw ImportJobSignal.invalidLocator
        }
        let result = try await importNormalizer.normalizeCommittedImport(
            candidateID: candidateID,
            expectedSHA256: fingerprint,
            expectedByteCount: byteCount
        )
        let prepared = TranscriptionPreparedAudio(
            captureSourceID: result.scratchCaptureSourceID,
            partCount: result.partCount,
            totalFrames: result.normalizedFrames,
            normalizedByteCount: result.normalizedByteCount,
            sourceDecodedFrames: result.sourceDecodedFrames,
            sourceSampleRate: result.sourceSampleRate,
            sourceChannels: result.sourceChannels
        )
        do {
            _ = try setPreparedTranscriptionAudio(jobID: job.id, claimID: claimID, prepared: prepared)
        } catch {
            throw ImportJobSignal.staleClaim
        }
        return prepared
    }

    private func handleNormalizerFailure(
        _ error: ImportNormalizationError, jobID: UUID, claimID: UUID
    ) -> ImportJobOutcome {
        switch error {
        case .cancelled:
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        case .fingerprintMismatch:
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .fingerprintMismatch,
                message: error.localizedDescription, retryable: false
            )
        case .byteCountMismatch, .stagedFileMissing, .candidateNotFound,
             .candidateNotCommitted, .emptyAudio, .shortAudio, .damagedAudio:
            // Fingerprint-verified bytes are immutable, so these cannot
            // heal by retrying; the job stays visibly failed (manual
            // retry remains available) and other jobs proceed.
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .audioMissing,
                message: error.localizedDescription, retryable: false
            )
        case .protectionNotApplied, .unreadableSource, .candidateLoadFailed:
            // Plausibly transient (e.g. device locked): one slow retry,
            // never a hot loop.
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .audioMissing,
                message: error.localizedDescription, retryable: true,
                retryAfter: Date().addingTimeInterval(300)
            )
        case .unsupportedAudioFormat:
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                message: error.localizedDescription, retryable: false
            )
        case .converterFailed, .converterDidNotFinish, .writeFailed:
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                message: error.localizedDescription, retryable: true,
                retryAfter: Date().addingTimeInterval(300)
            )
        case .verificationFailed, .outputMismatch:
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                message: error.localizedDescription, retryable: false
            )
        }
    }

    /// Apple imports: one bounded analyzer per completed part, fragments
    /// checkpointed with global timestamps (part start offset), cursor
    /// advancing only at part boundaries so a resume reprocesses at most
    /// the one unfinished part — whose fragment was never persisted, so
    /// no text duplicates.
    private func processAppleImportJob(
        jobID: UUID,
        claimID: UUID,
        engine: SpeechEngineKind,
        prepared: TranscriptionPreparedAudio,
        recovery: CaptureRecovery
    ) async -> ImportJobOutcome {
        guard let locale = appleLocales(for: engine).first else {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .engineUnavailable,
                message: "The job's frozen Apple engine has no locale.", retryable: false
            )
        }
        do {
            let (module, _) = try await transcriber(for: locale)
            guard await AssetInventory.status(forModules: [module]) == .installed else {
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: .engineUnavailable,
                    message: "\(locale.identifier) assets are not installed. Download them online first, then retry this job.",
                    retryable: false
                )
            }
        } catch {
            if Task.isCancelled || !canRunImportScheduler {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            }
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .engineUnavailable,
                message: error.localizedDescription, retryable: false
            )
        }
        var partStart = 0
        for part in recovery.parts {
            let partEnd = partStart + part.frameCount
            guard canRunImportScheduler, !Task.isCancelled else {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            }
            guard let current = currentTranscriptionJob(jobID), current.claimID == claimID else {
                return .stale
            }
            if current.sampleCursor >= partEnd {
                partStart = partEnd
                continue
            }
            let partReader: CapturePartReader
            do {
                // C3/C5 fix: this path analyzes ONE part at a time and passes
                // its global frame offset as `startFrame`, so the single-part
                // reader must see a LOCAL index of 1. `CapturePartReader`'s
                // 1…N contiguous contract describes a whole timeline, not one
                // part; feeding a part with its global index (2, 3, …) was
                // rejected on the second and later parts as "out of order,
                // missing a predecessor, or not finalized".
                let local = RecoveredCapturePart(
                    index: 1,
                    url: part.url,
                    isCommitted: part.isCommitted,
                    frameCount: part.frameCount,
                    strayTailBytes: part.strayTailBytes
                )
                partReader = try CapturePartReader(parts: [local], includeInprogress: false)
            } catch {
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: .audioMissing,
                    message: "Prepared import part \(part.index) could not be read: \(error.localizedDescription)",
                    retryable: false
                )
            }
            let pass: MeetingTranscriptPass
            do {
                pass = try await runPass(locale, parts: partReader, startFrame: partStart)
            } catch is CancellationError {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            } catch {
                if Task.isCancelled || !canRunImportScheduler {
                    return releaseImportClaim(jobID: jobID, claimID: claimID)
                }
                let kind: TranscriptionJobFailure.Kind = error.localizedDescription
                    .contains("assets are not installed") ? .engineUnavailable : .transcriptionFailed
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: kind,
                    message: error.localizedDescription, retryable: false
                )
            }
            do {
                let fragment = pass.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? nil : pass
                _ = try recordTranscriptionJobCheckpoint(
                    jobID: jobID, claimID: claimID, sampleCursor: partEnd,
                    transcriptPass: fragment, processingSeconds: pass.seconds
                )
            } catch {
                return .stale
            }
            partStart = partEnd
        }
        return await promoteClaimedJob(jobID: jobID, claimID: claimID, recovery: recovery)
    }

    /// Polyglot-Lion imports: ≤25 s windows over the prepared parts,
    /// cursor + stamped lines checkpointed together after each successful
    /// window (same flatten/stamp rules as the live pending path).
    private func processPolyglotImportJob(
        jobID: UUID,
        claimID: UUID,
        prepared: TranscriptionPreparedAudio,
        recovery: CaptureRecovery
    ) async -> ImportJobOutcome {
        #if PERSONAL_BETA && canImport(MLXAudioSTT)
        guard SpeechEngineSettings.isPolyglotModelInstalled() else {
            // Same rule as Parakeet: a missing model must keep the import in the
            // queue (awaiting retry), never terminally fail it, so it reappears
            // and auto-recovers once the download finishes.
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .engineUnavailable,
                message: "The Polyglot-Lion model is not downloaded yet. Download it in Settings; this job retries automatically.",
                retryable: true,
                retryAfter: Date().addingTimeInterval(120)
            )
        }
        let reader: CapturePartReader
        do {
            reader = try CapturePartReader(recovery: recovery, includeInprogress: false)
        } catch {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .audioMissing,
                message: "Prepared import audio could not be read: \(error.localizedDescription)",
                retryable: false
            )
        }
        let gate: @Sendable () async -> Bool = { [weak self] in
            await self?.canRunImportPolyglotWindow == true
        }
        while true {
            guard canRunImportScheduler, polyglotTask == nil, !Task.isCancelled else {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            }
            guard let current = currentTranscriptionJob(jobID), current.claimID == claimID else {
                return .stale
            }
            let cursor = current.sampleCursor
            guard cursor < prepared.totalFrames else { break }
            let windowEnd = min(cursor + PolyglotTranscriber.windowSampleLimit, prepared.totalFrames)
            guard windowEnd > cursor else {
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                    message: "The job's transcription cursor is invalid.", retryable: false
                )
            }
            let started = Date()
            let result: PolyglotTranscriber.Result
            do {
                result = try await PolyglotTranscriber.shared.transcribeWindow(
                    partReader: reader, samples: cursor..<windowEnd, mayRun: gate)
            } catch is CancellationError {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            } catch {
                if Task.isCancelled || !canRunImportScheduler || polyglotTask != nil {
                    return releaseImportClaim(jobID: jobID, claimID: claimID)
                }
                var kind: TranscriptionJobFailure.Kind = .transcriptionFailed
                if let transcribeError = error as? PolyglotTranscriber.TranscribeError,
                   case .modelNotDownloaded = transcribeError {
                    kind = .engineUnavailable
                }
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: kind,
                    message: error.localizedDescription, retryable: false
                )
            }
            var newLines: [String] = []
            for segment in result.segments {
                let flat = segment.text.split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                guard !flat.isEmpty else { continue }
                let start = CMTime(seconds: segment.startSeconds, preferredTimescale: 16_000)
                let end = CMTime(seconds: segment.endSeconds, preferredTimescale: 16_000)
                newLines.append(rangeStamp(for: CMTimeRange(start: start, end: end)) + flat)
            }
            do {
                _ = try recordTranscriptionJobCheckpoint(
                    jobID: jobID, claimID: claimID, sampleCursor: windowEnd,
                    transcriptLines: newLines,
                    processingSeconds: Date().timeIntervalSince(started)
                )
            } catch {
                return .stale
            }
        }
        return await promoteClaimedJob(jobID: jobID, claimID: claimID, recovery: recovery)
        #else
        return failClaimedImportJob(
            jobID: jobID, claimID: claimID, kind: .engineUnavailable,
            message: "The Polyglot-Lion engine is not included in this build; the job was kept for a build that includes it.",
            retryable: false
        )
        #endif
    }

    #if PERSONAL_BETA && canImport(MLXAudioSTT)
    private var canRunImportPolyglotWindow: Bool {
        canRunImportScheduler && polyglotTask == nil
    }
    #endif

    /// Parakeet Ultra imports: ≤25 s windows over the prepared parts, the same
    /// cursor + stamped-line checkpoint contract as the Polyglot import path.
    private func processParakeetUltraImportJob(
        jobID: UUID,
        claimID: UUID,
        prepared: TranscriptionPreparedAudio,
        recovery: CaptureRecovery
    ) async -> ImportJobOutcome {
        #if PERSONAL_BETA && canImport(FluidAudio)
        guard SpeechEngineSettings.isParakeetUltraModelInstalled() else {
            // A missing model must keep the import in the queue, not fail it
            // terminally: the job stays "awaiting retry" and auto-recovers the
            // moment the download finishes, instead of vanishing to "Needs
            // attention" and never reappearing in the transcription queue.
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .engineUnavailable,
                message: "The Parakeet Ultra model is not downloaded yet. Download it in Settings; this job retries automatically.",
                retryable: true,
                retryAfter: Date().addingTimeInterval(120)
            )
        }
        let reader: CapturePartReader
        do {
            reader = try CapturePartReader(recovery: recovery, includeInprogress: false)
        } catch {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .audioMissing,
                message: "Prepared import audio could not be read: \(error.localizedDescription)",
                retryable: false
            )
        }
        let gate: @Sendable () async -> Bool = { [weak self] in
            await self?.canRunImportParakeetWindow == true
        }
        while true {
            guard canRunImportScheduler, parakeetTask == nil, !Task.isCancelled else {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            }
            guard let current = currentTranscriptionJob(jobID), current.claimID == claimID else {
                return .stale
            }
            let cursor = current.sampleCursor
            guard cursor < prepared.totalFrames else { break }
            let windowEnd = min(cursor + ParakeetUltraTranscriber.windowSampleLimit, prepared.totalFrames)
            guard windowEnd > cursor else {
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                    message: "The job's transcription cursor is invalid.", retryable: false
                )
            }
            let started = Date()
            let result: ParakeetUltraTranscriber.Result
            do {
                result = try await ParakeetUltraTranscriber.shared.transcribeWindow(
                    partReader: reader, samples: cursor..<windowEnd, mayRun: gate)
            } catch is CancellationError {
                return releaseImportClaim(jobID: jobID, claimID: claimID)
            } catch {
                if Task.isCancelled || !canRunImportScheduler || parakeetTask != nil {
                    return releaseImportClaim(jobID: jobID, claimID: claimID)
                }
                var kind: TranscriptionJobFailure.Kind = .transcriptionFailed
                if let transcribeError = error as? ParakeetUltraTranscriber.TranscribeError,
                   case .modelNotDownloaded = transcribeError {
                    kind = .engineUnavailable
                }
                return failClaimedImportJob(
                    jobID: jobID, claimID: claimID, kind: kind,
                    message: error.localizedDescription, retryable: false
                )
            }
            var newLines: [String] = []
            for segment in result.segments {
                let flat = segment.text.split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                guard !flat.isEmpty else { continue }
                let start = CMTime(seconds: segment.startSeconds, preferredTimescale: 16_000)
                let end = CMTime(seconds: segment.endSeconds, preferredTimescale: 16_000)
                newLines.append(rangeStamp(for: CMTimeRange(start: start, end: end)) + flat)
            }
            do {
                _ = try recordTranscriptionJobCheckpoint(
                    jobID: jobID, claimID: claimID, sampleCursor: windowEnd,
                    transcriptLines: newLines,
                    processingSeconds: Date().timeIntervalSince(started)
                )
            } catch {
                return .stale
            }
        }
        return await promoteClaimedJob(jobID: jobID, claimID: claimID, recovery: recovery)
        #else
        return failClaimedImportJob(
            jobID: jobID, claimID: claimID, kind: .engineUnavailable,
            message: "The Parakeet Ultra engine is not included in this build; the job was kept for a build that includes it.",
            retryable: false
        )
        #endif
    }

    #if PERSONAL_BETA && canImport(FluidAudio)
    private var canRunImportParakeetWindow: Bool {
        canRunImportScheduler && parakeetTask == nil
    }
    #endif

    private func importPromotionPasses(for job: TranscriptionJob) -> [MeetingTranscriptPass] {
        switch job.engine {
        case .appleEnglish, .appleMandarin:
            var order: [String] = []
            var byLocale: [String: [MeetingTranscriptPass]] = [:]
            for fragment in job.transcriptPasses ?? [] {
                if byLocale[fragment.locale] == nil { order.append(fragment.locale) }
                byLocale[fragment.locale, default: []].append(fragment)
            }
            return order.map { locale in
                let fragments = byLocale[locale] ?? []
                let text = fragments
                    .map(\.text)
                    .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: "\n")
                return MeetingTranscriptPass(
                    locale: locale,
                    seconds: fragments.reduce(0) { $0 + $1.seconds },
                    text: text
                )
            }
        case .polyglotLion, .parakeetUltra:
            return [MeetingTranscriptPass(
                locale: "auto",
                seconds: job.processingSeconds ?? 0,
                text: (job.transcriptLines ?? []).joined(separator: "\n")
            )]
        }
    }

    private func promoteClaimedJob(
        jobID: UUID, claimID: UUID, recovery: CaptureRecovery
    ) async -> ImportJobOutcome {
        guard let job = currentTranscriptionJob(jobID), job.claimID == claimID else {
            return .stale
        }
        let passes = importPromotionPasses(for: job)
        guard passes.contains(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            return failClaimedImportJob(
                jobID: jobID, claimID: claimID, kind: .transcriptionFailed,
                message: "No speech was recognized.", retryable: false
            )
        }
        // Replay of an already-promoted job: promotion completes it without
        // touching the stored meeting, so a crash after the meeting commit
        // never re-runs the model or rewrites committed turns.
        if store.meetings.contains(where: { $0.id == job.sessionID }) {
            return promoteCompletedJob(jobID: jobID, claimID: claimID, passes: passes, speakerRun: nil)
        }
        // Capture priority and foreground cancellation: do not start a
        // potentially long acoustic pass unless the scheduler is still
        // runnable. Recheck after it finishes before committing anything.
        guard canRunImportScheduler, !Task.isCancelled else {
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        }
        let reader: CapturePartReader?
        do {
            reader = try CapturePartReader(recovery: recovery, includeInprogress: false)
        } catch {
            reader = nil
        }
        let speakerRun: SpeakerTurnRun
        if let reader {
            // Queue UI can name this phase honestly; `defer` clears it on
            // every exit, including cancellation.
            speakerDiarizationJobID = jobID
            speakerDiarizationProgress = 0
            defer {
                if speakerDiarizationJobID == jobID { speakerDiarizationJobID = nil }
                if speakerDiarizationJobID == nil { speakerDiarizationProgress = nil }
            }
            speakerRun = await speakerTurnRun(for: passes, reader: reader) {
                [weak self] fraction in
                guard let self, self.speakerDiarizationJobID == jobID else { return }
                self.speakerDiarizationProgress = fraction
            }
        } else {
            speakerRun = SpeakerTurnRun(
                assignments: [],
                note: "Transcript saved without speaker turns: the diarization pass could not read the recorded audio. Text and timestamps are unaffected.",
                status: .audioUnreadable
            )
        }
        // The transcription claim and the foreground stay authoritative across
        // the diarization await. A cancelled pass is released without failure
        // so the next claim retries promotion with its cursor/text intact.
        guard !Task.isCancelled, canRunImportScheduler,
              let fresh = currentTranscriptionJob(jobID), fresh.claimID == claimID else {
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        }
        guard speakerRun.status != .cancelled else {
            return releaseImportClaim(jobID: jobID, claimID: claimID)
        }
        return promoteCompletedJob(
            jobID: jobID, claimID: claimID, passes: passes, speakerRun: speakerRun
        )
    }

    /// One atomic promotion for both engines. Diarization never blocks or
    /// fails the commit: a model/audio/inference failure arrives here as an
    /// empty run plus its honest note, and the transcript is still stored.
    private func promoteCompletedJob(
        jobID: UUID,
        claimID: UUID,
        passes: [MeetingTranscriptPass],
        speakerRun: SpeakerTurnRun?
    ) -> ImportJobOutcome {
        let assignments = speakerRun?.assignments ?? []
        let turns = Self.storedSpeakerTurns(from: assignments)
        let evidence = speakerRun?.evidence(turnCount: turns?.count ?? 0)
        do {
            _ = try promoteTranscriptionJobResult(
                jobID: jobID,
                claimID: claimID,
                passes: passes,
                speakerAssignments: assignments,
                speakerDiarization: evidence
            )
            return .completed
        } catch {
            return .stale
        }
    }

    private func releaseImportClaim(jobID: UUID, claimID: UUID) -> ImportJobOutcome {
        do {
            _ = try releaseTranscriptionClaim(jobID: jobID, claimID: claimID)
            return .suspended
        } catch {
            return .stale
        }
    }

    private func failClaimedImportJob(
        jobID: UUID,
        claimID: UUID,
        kind: TranscriptionJobFailure.Kind,
        message: String,
        retryable: Bool,
        retryAfter: Date? = nil
    ) -> ImportJobOutcome {
        do {
            _ = try failTranscriptionJob(
                jobID: jobID, claimID: claimID, kind: kind, message: message,
                retryable: retryable, retryAfter: retryAfter
            )
            return .failed
        } catch {
            return .stale
        }
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private func fileDateIfPresent(_ url: URL) throws -> Date? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return attributes[.creationDate] as? Date ?? attributes[.modificationDate] as? Date ?? Date()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // Already removed, including a previous cleanup interrupted before its state was cleared.
        }
    }

    func renameMeeting(_ id: UUID, title: String) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProbeError("Enter a meeting title.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else { return }
        var updated = store
        updated.meetings[index].title = trimmed
        try persist(updated)
    }

    /// Pins or unpins a meeting (Build 14). Display-only state: the store's
    /// newest-first order is unchanged, and unpinning writes nil so older
    /// stores stay byte-compatible. No status-line side effects.
    func setMeetingPinned(_ id: UUID, pinned: Bool) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else { return }
        let value: Bool? = pinned ? true : nil
        guard store.meetings[index].isPinned != value else { return }
        var updated = store
        updated.meetings[index].isPinned = value
        try persist(updated)
    }

    /// Files a meeting into a folder, or clears it when `folderName` is nil or
    /// blank (Build 14). The name is trimmed, whitespace-collapsed, and capped
    /// at 40 characters; a case-insensitive match reuses an existing folder's
    /// spelling. No status-line side effects.
    func setMeetingFolder(_ id: UUID, folderName: String?) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else { return }
        let normalized = Self.normalizedFolderName(
            folderName,
            existing: store.meetings.compactMap(\.folderName)
        )
        guard store.meetings[index].folderName != normalized else { return }
        var updated = store
        updated.meetings[index].folderName = normalized
        try persist(updated)
    }

    /// Nil/blank clears; otherwise collapse whitespace and newlines to single
    /// spaces and cap at 40 characters. Existing folders win spelling on a
    /// case-insensitive match so the Library picker stays duplicate-free.
    private static func normalizedFolderName(_ raw: String?, existing: [String]) -> String? {
        guard let raw else { return nil }
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let capped = String(collapsed.prefix(40)).trimmingCharacters(in: .whitespaces)
        guard !capped.isEmpty else { return nil }
        let match = existing
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.compare(capped, options: .caseInsensitive) == .orderedSame }
        return match ?? capped
    }

    /// Adds one personal-vocabulary entry, or replaces the canonical spelling
    /// of an existing alias (Gate 2, U2). `alias` is required; a blank
    /// `canonical` stores a plain extra term (canonical == alias). Both
    /// spellings are trimmed, whitespace-collapsed, and capped at 64
    /// characters. One alias keeps one meaning, so re-adding an alias updates
    /// it in place and keeps its list position.
    ///
    /// Search-only: the store's transcript and note text is never rewritten,
    /// no segment id changes, and corrections are unaffected.
    @discardableResult
    func setVocabularyEntry(alias: String, canonical: String?) throws -> VocabularyEntry {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let normalizedAlias = PersonalVocabulary.normalized(alias) else {
            throw ProbeError("Enter the word or phrase to match.")
        }
        let normalizedCanonical = PersonalVocabulary.normalized(canonical ?? "") ?? normalizedAlias
        var entries = PersonalVocabulary.sanitized(store.personalVocabulary ?? [])
        let entry = VocabularyEntry(alias: normalizedAlias, canonical: normalizedCanonical)
        let aliasKey = normalizedAlias.lowercased()
        if let index = entries.firstIndex(where: { $0.alias.lowercased() == aliasKey }) {
            guard entries[index] != entry else { return entry }
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        var updated = store
        updated.personalVocabulary = entries
        try persist(updated, meetingRowsChanged: false)
        return entry
    }

    /// Removes one personal-vocabulary entry by its stored spelling pair.
    /// Removing the last entry writes nil, so a store with no vocabulary stays
    /// byte-identical to one written before this field existed.
    func removeVocabularyEntry(_ entry: VocabularyEntry) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let entries = PersonalVocabulary.sanitized(store.personalVocabulary ?? [])
        let remaining = entries.filter { $0.id != entry.id }
        guard remaining.count != entries.count else { return }
        var updated = store
        updated.personalVocabulary = remaining.isEmpty ? nil : remaining
        try persist(updated, meetingRowsChanged: false)
    }

    /// Attaches (non-nil) or clears (nil) a display name for one anonymous
    /// speaker ordinal (Gate 2, slice 2). Label-only: the stored transcript
    /// passes are never rewritten, so a text correction cannot move or lose
    /// the name, and naming can never change what was said. The name is
    /// trimmed and whitespace-collapsed; blank clears it, and clearing the
    /// last name removes the key again so older stores stay byte-compatible.
    /// Naming is only accepted for an ordinal this meeting's turns actually
    /// contain.
    func setSpeakerName(meetingID: UUID, ordinal: Int, name: String?) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == meetingID }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        guard store.meetings[index].speakerTurns?.contains(where: { $0.ordinal == ordinal }) == true else {
            throw ProbeError("That speaker is not part of this meeting.")
        }
        var names = store.meetings[index].speakerNames ?? [:]
        if let normalized = PersonReferenceDerivation.normalizedSpeakerName(name) {
            names[ordinal] = normalized
        } else {
            names.removeValue(forKey: ordinal)
        }
        let value: [Int: String]? = names.isEmpty ? nil : names
        guard store.meetings[index].speakerNames != value else { return }
        var updated = store
        updated.meetings[index].speakerNames = value
        // A name change can promote a mentioned person to said-by; rebuilding
        // the already-reviewable suggestions keeps them honest. Extraction
        // itself never starts here: with no stored references, nothing runs.
        if updated.meetings[index].personReferences != nil {
            updated.meetings[index].personReferences = updated.meetings[index].refreshingPersonReferences()
        }
        try persist(updated)
    }

    /// Marks (true) or unmarks (false) one speaker ordinal as the founder
    /// ("This is me"). Purely a label; never derived from audio or text and
    /// never rewritten into the transcript. Clearing the mark is the only
    /// way back to nil, so older stores stay byte-compatible.
    func setSpeakerSelf(meetingID: UUID, ordinal: Int, isSelf: Bool) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == meetingID }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        guard store.meetings[index].speakerTurns?.contains(where: { $0.ordinal == ordinal }) == true else {
            throw ProbeError("That speaker is not part of this meeting.")
        }
        let value: Int? = isSelf ? ordinal : nil
        guard store.meetings[index].selfSpeakerOrdinal != value else { return }
        var updated = store
        updated.meetings[index].selfSpeakerOrdinal = value
        try persist(updated)
    }

    /// Explicit "Find people" action (Gate 4 groundwork): deterministically
    /// derives reviewable person suggestions from this meeting's stored
    /// transcript plus the speaker names the founder confirmed, cites the
    /// segments each one came from, and persists them. It never derives
    /// anything on meeting open, on transcript commit, or implicitly after a
    /// correction; it returns the suggestion count.
    /// The Knowledge Map / search index read `meeting.personReferences` and
    /// must drop an entry when `isStalePersonReference` says its citations
    /// are gone (see `MeetingRecord.refreshingPersonReferences`).
    func findPeople(meetingID: UUID) throws -> Int {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == meetingID }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        var updated = store
        let references = updated.meetings[index].refreshingPersonReferences()
        guard updated.meetings[index].personReferences != references else {
            return references?.count ?? 0
        }
        updated.meetings[index].personReferences = references
        try persist(updated)
        return references?.count ?? 0
    }

    func deleteMeeting(_ id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let removedIndex = store.meetings.firstIndex(where: { $0.id == id }) else { return }
        let removedRecord = store.meetings[removedIndex]
        let affectedRecapDays = Set(DayRecapPlanner.dayKeys(in: [removedRecord], calendar: .current))
        var updated = store
        let shouldCleanAudio = updated.pending?.id == id && updated.pending?.transcriptSaved == true
        let removedMeeting = MemoryLink(kind: .meeting, id: id)
        updated.meetings.removeAll { $0.id == id }
        // Person references only ever live on their meeting, so deleting the
        // meeting deletes its cited evidence in the same write. The Knowledge
        // Map / index (next slice) must drop every entry whose sessionIDs
        // include this meeting id — nothing outlives its citations.
        updated.meetings = removingMeetingLinks(to: id, from: updated.meetings)
        updated.notes = removingLinks(to: removedMeeting, from: notes)
        // Build 23: a derived memory fact does not outlive the meeting that
        // evidenced it. Derived facts citing the deleted meeting are removed;
        // a founder-authored (manual) fact is kept, because the founder is its
        // source, but its now-dangling citation is cleared instead of pointing
        // at a record that no longer exists.
        updated.facts = Self.factsRemovingSource(removedMeeting, from: updated.facts)
        // Gate 4 R6: a stored chat answer that cited this meeting must never
        // keep pointing at it unmarked. The affected turns are flagged stale in
        // the same write that removes the source; their text stays readable.
        if let sessions = updated.chatSessions {
            updated.chatSessions = ChatHistory.markingDeletedSource(removedMeeting, in: sessions)
        }
        updated.dismissedSuggestedRelationships = removingDismissedRelationships(
            involving: removedMeeting,
            from: updated.dismissedSuggestedRelationships
        )
        // C7: a meeting promoted from a queue job owns that job's audio.
        // Deleting the meeting cancels the job in the same persist, and its
        // audio is removed right after unless the user explicitly retained
        // it. Removal failures are not silent orphans: once stamped, the job
        // no longer references its directories, so the 24-hour orphan sweep
        // reclaims whatever is left.
        var jobsAudioToRemove: [TranscriptionJob] = []
        if var queue = updated.transcriptionQueue {
            var queueChanged = false
            for index in queue.indices where queue[index].resultMeetingID == id {
                queueChanged = true
                queue[index].state = .cancelled
                queue[index].updatedAt = Date()
                if queue[index].audioRemovedAt == nil, queue[index].retainAudio != true {
                    queue[index].audioRemovedAt = Date()
                    jobsAudioToRemove.append(queue[index])
                }
                // A deleted meeting must forget its import identity so the same
                // file is importable again: write the durable adoption tombstone
                // and, since that does not by itself unblock `stage()`'s SHA-256
                // dedup, also drop the committed manifest. Retained audio stays;
                // only `manifest.json` is removed.
                if let candidateID = queue[index].locator.importCandidateID {
                    var retired = updated.retiredImportCandidateIDs ?? []
                    if !retired.contains(candidateID) {
                        retired.append(candidateID)
                        retired.sort { $0.uuidString < $1.uuidString }
                        updated.retiredImportCandidateIDs = retired
                    }
                    let manifestURL = AudioImportStore.defaultRootDirectory
                        .appending(path: candidateID.uuidString, directoryHint: .isDirectory)
                        .appending(path: AudioImportStore.manifestFileName)
                    try? FileManager.default.removeItem(at: manifestURL)
                }
            }
            if queueChanged { updated.transcriptionQueue = queue }
        }
        if var postWork = updated.postTranscriptionWork {
            postWork.removeAll { $0.meetingID == id }
            updated.postTranscriptionWork = postWork.isEmpty ? nil : postWork
        }
        Self.invalidatingRecaps(forDayKeys: affectedRecapDays, in: &updated)
        try persist(updated)
        if shouldCleanAudio { clearAudio() }
        for job in jobsAudioToRemove {
            for url in removableAudioDirectories(for: job)
            where !isAudioDirectoryNeededByOtherJob(url, excluding: job.id) {
                _ = HootzStorageAccounting.removeDirectory(at: url)
            }
        }
        // M4: a deleted source must not reappear in a recap. Its day(s) were
        // invalidated in the source commit above; rebuild only those days
        // off-main against current evidence.
        scheduleEditedDayRecapRefresh(dayKeys: affectedRecapDays)
        DownstreamService.noteDeleted(meetingID: id)
    }

    func saveNote(_ note: NoteRecord) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var saved = note
        saved.title = saved.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !saved.title.isEmpty else { throw ProbeError("Enter a note title.") }
        let known = Set(store.meetings.map { MemoryLink(kind: .meeting, id: $0.id) }
            + notes.map { MemoryLink(kind: .note, id: $0.id) })
        var included = Set<MemoryLink>()
        saved.links = saved.links.filter {
            known.contains($0) && $0 != MemoryLink(kind: .note, id: saved.id) && included.insert($0).inserted
        }
        var updated = store
        var updatedNotes = notes
        if let index = updatedNotes.firstIndex(where: { $0.id == saved.id }) {
            updatedNotes[index] = saved
        } else {
            updatedNotes.append(saved)
        }
        updated.notes = updatedNotes
        try persist(updated, meetingRowsChanged: false)
    }

    func deleteNote(_ id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        let removedNote = MemoryLink(kind: .note, id: id)
        updated.notes = removingLinks(to: removedNote, from: notes.filter { $0.id != id })
        // Same rule as deleting a meeting: a fact that cited this note keeps
        // only founder-authored text, never a dangling citation.
        updated.facts = Self.factsRemovingSource(removedNote, from: updated.facts)
        // Gate 4 R6: mark chat answers that cited this note stale as well.
        if let sessions = updated.chatSessions {
            updated.chatSessions = ChatHistory.markingDeletedSource(removedNote, in: sessions)
        }
        updated.dismissedSuggestedRelationships = removingDismissedRelationships(
            involving: removedNote,
            from: updated.dismissedSuggestedRelationships
        )
        try persist(updated, meetingRowsChanged: false)
    }

    // MARK: - Suggested relationships (Build 13)

    /// Stable unordered-pair key shared with KnowledgeMapView. Tokens are
    /// sorted, so A↔B and B↔A persist as the same dismissal.
    static func suggestedRelationshipKey(_ a: MemoryLink, _ b: MemoryLink) -> String {
        let left = relationshipToken(a)
        let right = relationshipToken(b)
        return left < right ? "\(left)|\(right)" : "\(right)|\(left)"
    }

    private static func relationshipToken(_ link: MemoryLink) -> String {
        "\(link.kind.rawValue):\(link.id.uuidString)"
    }

    /// Writes the one canonical stored link for a confirmed suggestion. A
    /// note endpoint owns the link in `NoteRecord.links` (the existing
    /// authority); a meeting↔meeting pair is stored on the lexicographically
    /// smaller meeting ID so the same pair always lands in the same place.
    /// Repeating a confirmation is a no-op, never a duplicate.
    func confirmSuggestedRelationship(from source: MemoryLink, to target: MemoryLink) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard source != target else { throw ProbeError("A record cannot link to itself.") }
        let known = Set(store.meetings.map { MemoryLink(kind: .meeting, id: $0.id) }
            + notes.map { MemoryLink(kind: .note, id: $0.id) })
        guard known.contains(source), known.contains(target) else {
            throw ProbeError("That record is no longer available.")
        }

        var updated = store
        let pairKey = Self.suggestedRelationshipKey(source, target)
        let remainingDismissals = (updated.dismissedSuggestedRelationships ?? [])
            .filter { $0 != pairKey }
        updated.dismissedSuggestedRelationships = remainingDismissals.isEmpty ? nil : remainingDismissals

        if source.kind == .note || target.kind == .note {
            let owner: MemoryLink
            let other: MemoryLink
            if source.kind == .note, target.kind == .note {
                if source.id.uuidString < target.id.uuidString {
                    owner = source
                    other = target
                } else {
                    owner = target
                    other = source
                }
            } else if source.kind == .note {
                owner = source
                other = target
            } else {
                owner = target
                other = source
            }
            guard var storedNotes = updated.notes,
                  let index = storedNotes.firstIndex(where: { $0.id == owner.id })
            else { throw ProbeError("That note is no longer available.") }
            if !storedNotes[index].links.contains(other) {
                storedNotes[index].links.append(other)
            }
            updated.notes = storedNotes
        } else {
            let owner: MemoryLink
            let other: MemoryLink
            if source.id.uuidString < target.id.uuidString {
                owner = source
                other = target
            } else {
                owner = target
                other = source
            }
            guard let index = updated.meetings.firstIndex(where: { $0.id == owner.id })
            else { throw ProbeError("That meeting is no longer available.") }
            var linked = updated.meetings[index].linkedMeetingIDs ?? []
            if !linked.contains(other.id) {
                linked.append(other.id)
                linked.sort { $0.uuidString < $1.uuidString }
            }
            updated.meetings[index].linkedMeetingIDs = linked
        }
        try persist(updated)
    }

    /// Persists only the unordered pair key. Recomputing suggestions filters
    /// these keys, so a dismissed pair never comes back on its own.
    func dismissSuggestedRelationship(from source: MemoryLink, to target: MemoryLink) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard source != target else { return }
        let pairKey = Self.suggestedRelationshipKey(source, target)
        var updated = store
        var keys = updated.dismissedSuggestedRelationships ?? []
        guard !keys.contains(pairKey) else { return }
        keys.append(pairKey)
        keys.sort()
        updated.dismissedSuggestedRelationships = keys
        try persist(updated, meetingRowsChanged: false)
    }

    private func removingLinks(to target: MemoryLink, from notes: [NoteRecord]) -> [NoteRecord] {
        notes.map { note in
            var updated = note
            updated.links.removeAll { $0 == target }
            return updated
        }
    }

    private func removingMeetingLinks(to id: UUID, from meetings: [MeetingRecord]) -> [MeetingRecord] {
        meetings.map { meeting in
            guard var linked = meeting.linkedMeetingIDs, linked.contains(id) else { return meeting }
            linked.removeAll { $0 == id }
            var updated = meeting
            updated.linkedMeetingIDs = linked.isEmpty ? nil : linked
            return updated
        }
    }

    private func removingDismissedRelationships(
        involving link: MemoryLink,
        from keys: [String]?
    ) -> [String]? {
        guard let keys else { return nil }
        let token = Self.relationshipToken(link)
        let remaining = keys.filter { key in
            !key.split(separator: "|").contains(where: { part in
                String(part) == token
            })
        }
        return remaining.isEmpty ? nil : remaining
    }

    /// Drops the facts whose citation pointed at a deleted record. A derived
    /// fact is evidence about that record, so it goes with it; a manual fact is
    /// the founder's own text, so only its now-dangling citation is cleared.
    /// Returns the input unchanged when nothing cited the record, so an
    /// unrelated delete never rewrites the fact list.
    private static func factsRemovingSource(_ link: MemoryLink, from facts: [MemoryFact]?) -> [MemoryFact]? {
        guard let facts else { return nil }
        var changed = false
        let remaining: [MemoryFact] = facts.compactMap { fact in
            guard fact.source?.link == link else { return fact }
            changed = true
            guard fact.category == .manual else { return nil }
            var detached = fact
            detached.source = nil
            detached.updatedAt = Date()
            return detached
        }
        guard changed else { return facts }
        return remaining.isEmpty ? nil : remaining
    }

    /// Removes unconfirmed facts that quoted a transcript line that was just
    /// corrected. Mirrors `invalidateDerivedContent` for action items: a
    /// suggestion whose evidence no longer exists is invalidated outright,
    /// while a confirmed fact is never silently deleted — the review UI flags
    /// it with `MeetingRecord.isStaleMemoryFact` instead.
    private static func removingSuggestedFacts(citing segmentID: String, from facts: [MemoryFact]?) -> [MemoryFact]? {
        guard let facts else { return nil }
        let remaining = facts.filter {
            !($0.state == .suggested && $0.source?.segmentID == segmentID)
        }
        guard remaining.count != facts.count else { return facts }
        return remaining.isEmpty ? nil : remaining
    }

    func correctSegment(meetingID: UUID, segmentID: String, text: String) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        guard let meetingIndex = updated.meetings.firstIndex(where: { $0.id == meetingID }),
              let segment = updated.meetings[meetingIndex].segments.first(where: { $0.id == segmentID }),
              let passIndex = updated.meetings[meetingIndex].passes.firstIndex(where: { $0.locale == segment.locale })
        else { throw ProbeError("That transcript source is no longer available.") }
        let corrected = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !corrected.isEmpty else { throw ProbeError("Enter an updated transcript line.") }
        let pass = updated.meetings[meetingIndex].passes[passIndex]
        guard let revised = Self.replacingTranscriptLine(
            in: pass, lineIndex: segment.lineIndex, timestamp: segment.timestamp, text: corrected
        ) else {
            throw ProbeError("That transcript line is no longer available.")
        }
        let textChanged = revised != pass.text
        if textChanged {
            // Remember the exact text this edit replaces, so Undo can verify
            // and restore it once. Speaker evidence is deliberately untouched.
            let wasUnclear = updated.meetings[meetingIndex].isSegmentUnclear(segment.id)
            updated.meetings[meetingIndex].recordCorrection(TranscriptCorrection(
                segmentID: segment.id,
                previousText: segment.text,
                correctedText: corrected,
                at: Date(),
                wasUnclear: wasUnclear
            ))
            // A manually supplied reading makes the "unclear" mark about the
            // old wording obsolete; undo puts it back.
            updated.meetings[meetingIndex].setSegmentUnclear(segment.id, isUnclear: false)
        }
        updated.meetings[meetingIndex].passes[passIndex] = MeetingTranscriptPass(
            locale: pass.locale, seconds: pass.seconds, text: revised
        )
        if revised != pass.text {
            invalidateDerivedContent(&updated.meetings[meetingIndex], changedSegmentID: segment.id)
            // Build 23: an unconfirmed memory that quoted this line is no
            // longer grounded. Confirmed facts stay (the review UI marks them
            // stale) exactly like confirmed action items.
            updated.facts = Self.removingSuggestedFacts(citing: segment.id, from: updated.facts)
            // Gate 4 R6: an Ask answer that cited this line is now stale, and
            // says so instead of silently quoting text that changed.
            if let sessions = updated.chatSessions {
                updated.chatSessions = ChatHistory.markingChangedSegment(segment.id, in: sessions)
            }
        }
        let affectedRecapDays: Set<String> = textChanged
            ? Set(DayRecapPlanner.dayKeys(
                in: [store.meetings[meetingIndex], updated.meetings[meetingIndex]],
                calendar: .current
            ))
            : []
        // M4: invalidate the affected day recaps in the same library commit,
        // then rebuild only those days off-main. A stale recap is never shown
        // (the old entry is gone before this call returns), and editing one
        // line no longer triggers a synchronous library-wide recap pass.
        Self.invalidatingRecaps(forDayKeys: affectedRecapDays, in: &updated)
        try persist(updated)
        if textChanged {
            scheduleEditedDayRecapRefresh(dayKeys: affectedRecapDays)
            DownstreamService.noteRevised(updated.meetings[meetingIndex])
        }
    }

    /// Takes back the most recent accepted text correction for this meeting,
    /// at most once (Gate 2, U4). Restores only the line's text, plus the
    /// unclear mark the correction cleared (a newer mark is left alone):
    /// speaker turns, speaker names, and "This is me" are untouched, and
    /// dependent content invalidated by the correction (summary, unconfirmed
    /// proposals, person citations) is not resurrected — it stays invalidated
    /// because the transcript changed again. Refuses when the line was edited
    /// again since the correction, so an undo never overwrites newer work.
    /// Returns the restored segment id, or nil when nothing is pending.
    @discardableResult
    func undoLastCorrection(meetingID: UUID) throws -> String? {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let meetingIndex = store.meetings.firstIndex(where: { $0.id == meetingID }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        guard let correction = store.meetings[meetingIndex].undoableCorrection else { return nil }
        guard let segment = store.meetings[meetingIndex].segments.first(where: { $0.id == correction.segmentID }),
              let passIndex = store.meetings[meetingIndex].passes.firstIndex(where: { $0.locale == segment.locale })
        else { throw ProbeError("That transcript line is no longer available to undo.") }
        guard segment.text == correction.correctedText else {
            throw ProbeError("That line changed again after the correction, so it can't be undone. Nothing was changed.")
        }
        let pass = store.meetings[meetingIndex].passes[passIndex]
        guard let restored = Self.replacingTranscriptLine(
            in: pass, lineIndex: segment.lineIndex, timestamp: segment.timestamp, text: correction.previousText
        ) else {
            throw ProbeError("That transcript line is no longer available to undo.")
        }
        var updated = store
        var history = updated.meetings[meetingIndex].correctionHistory ?? []
        history.removeLast()
        updated.meetings[meetingIndex].correctionHistory = history.isEmpty ? nil : history
        updated.meetings[meetingIndex].transcriptRevision =
            (updated.meetings[meetingIndex].transcriptRevision ?? 0) + 1
        updated.meetings[meetingIndex].passes[passIndex] = MeetingTranscriptPass(
            locale: pass.locale, seconds: pass.seconds, text: restored
        )
        // The correction cleared an unclear mark it replaced; restoring the
        // old wording puts it back. A mark the founder added after the
        // correction is newer than the undo and is left alone.
        if correction.wasUnclear {
            updated.meetings[meetingIndex].setSegmentUnclear(segment.id, isUnclear: true)
        }
        invalidateDerivedContent(&updated.meetings[meetingIndex], changedSegmentID: segment.id)
        updated.facts = Self.removingSuggestedFacts(citing: segment.id, from: updated.facts)
        if let sessions = updated.chatSessions {
            updated.chatSessions = ChatHistory.markingChangedSegment(segment.id, in: sessions)
        }
        let affectedRecapDays = Set(DayRecapPlanner.dayKeys(
            in: [store.meetings[meetingIndex], updated.meetings[meetingIndex]],
            calendar: .current
        ))
        Self.invalidatingRecaps(forDayKeys: affectedRecapDays, in: &updated)
        try persist(updated)
        scheduleEditedDayRecapRefresh(dayKeys: affectedRecapDays)
        DownstreamService.noteRevised(updated.meetings[meetingIndex])
        return segment.id
    }

    /// Marks (true) or clears (false) one transcript line as unclear (Gate 2,
    /// U4). Manual only: nothing about the wording is inspected, and the
    /// stored line is never rewritten. Speaker evidence is untouched. Returns
    /// whether the stored flag actually changed.
    @discardableResult
    func setSegmentUnclear(meetingID: UUID, segmentID: String, isUnclear: Bool) throws -> Bool {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == meetingID }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        guard store.meetings[index].segments.contains(where: { $0.id == segmentID }) else {
            throw ProbeError("That transcript line is no longer available.")
        }
        guard store.meetings[index].isSegmentUnclear(segmentID) != isUnclear else { return false }
        var updated = store
        updated.meetings[index].setSegmentUnclear(segmentID, isUnclear: isUnclear)
        try persist(updated)
        return true
    }

    /// Rebuilds one stored pass line from its verbatim stamp plus new text.
    /// Nil when the line index no longer exists. Shared by correction and
    /// undo so both rewrite a line identically.
    private static func replacingTranscriptLine(
        in pass: MeetingTranscriptPass, lineIndex: Int, timestamp: String?, text: String
    ) -> String? {
        var lines = pass.text.components(separatedBy: "\n")
        guard lines.indices.contains(lineIndex) else { return nil }
        let stamp = timestamp.map { "[\($0)] " } ?? ""
        lines[lineIndex] = stamp + text
        return lines.joined(separator: "\n")
    }

    /// Shared dependent-content invalidation after an accepted text change
    /// (correction or undo). The transcript change itself must already be
    /// applied. A summary and unconfirmed proposals citing the changed line
    /// are invalidated; confirmed proposals stay stored and are flagged stale
    /// at read time; existing person suggestions are rebuilt from the current
    /// text. Daily Recap keys its in-memory day summary on
    /// `transcriptRevision`, and Ask re-validates each cited line against its
    /// current text, so neither needs a push here.
    private func invalidateDerivedContent(_ meeting: inout MeetingRecord, changedSegmentID: String) {
        #if PERSONAL_BETA
        // A real text change invalidates any generated summary so a stale
        // model summary never outlives the transcript it came from; the
        // meeting sheet falls back to the transcript.
        meeting.summary = nil
        meeting.summaryCitations = nil
        // Unconfirmed proposals that cited the corrected line are
        // invalidated outright. Confirmed items are never silently
        // deleted: they stay stored, and the meeting detail flags their
        // citation as stale because the saved source text no longer
        // matches the corrected line.
        if let items = meeting.actionItems {
            meeting.actionItems = items.filter {
                $0.confirmed || $0.sourceID != changedSegmentID
            }
        }
        #endif
        // Person suggestions cite exact lines: a corrected line may no longer
        // contain the name it was cited for. Rebuilding keeps only cited
        // occurrences that still exist (nothing is invented, nothing is
        // auto-extracted from a meeting that never ran Find people).
        if meeting.personReferences != nil {
            meeting.personReferences = meeting.refreshingPersonReferences()
        }
        // M7: an unconfirmed calendar-event suggestion that cited the corrected
        // line is invalidated outright; a confirmed one stays stored and is
        // flagged stale at read time, exactly like a confirmed action item.
        if let suggestions = meeting.calendarEventSuggestions {
            meeting.calendarEventSuggestions = suggestions.filter {
                $0.confirmed || $0.sourceID != changedSegmentID
            }
        }
    }

    func loadBetaFixtures() throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        let existing = Set(store.meetings.map(\.id))
        updated.meetings += BetaFixtures.meetings.filter { !existing.contains($0.id) }
        let noteID = UUID(uuidString: "07BCE3F6-B731-426A-A3AB-D9DE4A243B80")!
        if !notes.contains(where: { $0.id == noteID }), let first = BetaFixtures.meetings.first {
            updated.notes = notes + [NoteRecord(
                id: noteID, title: "Synthetic decision journal",
                body: "An example note linking a product review to the next meeting.",
                modifiedAt: first.createdAt,
                links: [MemoryLink(kind: .meeting, id: first.id)]
            )]
        }
        try persist(updated)
    }

    func loadSyntheticMeetings() throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let fixtures = [
            MeetingRecord(
                id: UUID(uuidString: "47AE74E8-1E48-43C5-9904-B6062964D9A1")!,
                title: "Synthetic prototype planning",
                createdAt: Date(timeIntervalSince1970: 1_797_244_800),
                passes: [
                    MeetingTranscriptPass(
                        locale: "en-US", seconds: 0,
                        text: "[0.0s] The prototype uses twelve microphones.\n[8.0s] Keep the API and remove the export button."
                    ),
                    MeetingTranscriptPass(
                        locale: "zh-CN", seconds: 0,
                        text: "[4.0s] 第一批先做五台，不是五十台。"
                    )
                ]
            ),
            MeetingRecord(
                id: UUID(uuidString: "07BCE3F6-B731-426A-A3AB-D9DE4A242E5B")!,
                title: "Synthetic draft follow-up",
                createdAt: Date(timeIntervalSince1970: 1_797_331_200),
                passes: [
                    MeetingTranscriptPass(
                        locale: "en-US", seconds: 0,
                        text: "[0.0s] The draft is due on Monday instead of Friday.\n[7.0s] The battery test still needs an owner."
                    )
                ]
            )
        ]
        let existingIDs = Set(store.meetings.map(\.id))
        let missing = fixtures.filter { !existingIDs.contains($0.id) }
        guard !missing.isEmpty else { return }
        var updated = store
        updated.meetings.append(contentsOf: missing)
        try persist(updated)
    }

    /// Regression hook for the simulator smoke: appends one meeting with a
    /// fresh title, so every call changes the envelope (meetingCount +1) and
    /// inserts a meeting row through the bounded delta path. The smoke reads
    /// the SQLite DB directly to confirm the envelope was persisted.
    func debugPersistSmoke() throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        updated.meetings.append(MeetingRecord(
            id: UUID(),
            title: "persist-smoke-\(UUID().uuidString)",
            createdAt: Date(),
            passes: [MeetingTranscriptPass(
                locale: "en-US", seconds: 0, text: "[0.0s] persist smoke fixture."
            )]
        ))
        try persist(updated)
    }

    func checkAssets(install: Bool) async {
        guard !busy, !recording else { return }
        working = true
        defer { working = false }
        var report: [String] = []
        for requested in activeLocales {
            do {
                let (module, resolvedLocale) = try await transcriber(for: requested)
                if install, let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                    assets = report + ["\(requested.identifier): downloading…"]
                    try await request.downloadAndInstall()
                }
                let state = await AssetInventory.status(forModules: [module])
                report.append("\(requested.identifier) → \(resolvedLocale.identifier): \(state)")
            } catch {
                report.append("\(requested.identifier): \(error.localizedDescription)")
            }
        }
        assets = report
    }

    /// Locales of the active Apple engine whose assets are not installed yet.
    func missingAppleAssetLocales() async -> [Locale] {
        var missing: [Locale] = []
        for locale in activeLocales {
            guard let module = try? await transcriber(for: locale) else {
                missing.append(locale)
                continue
            }
            if await AssetInventory.status(forModules: [module.0]) != .installed {
                missing.append(locale)
            }
        }
        return missing
    }

    /// C3 parts capture is enabled for every engine in the personal builds,
    /// where the shared part store/scanner and the bounded reader are
    /// compiled. This is independent of MLX: an Apple-only build uses the
    /// same parts recorder and the Apple analyzer reads those parts. A
    /// legacy non-personal build keeps the single `sample.caf` path exactly
    /// as before; a `.parts` pending row written by a newer build is still
    /// restored, preserved and read through the bounded reader there.
    private static var partCaptureAvailable: Bool {
        #if PERSONAL_BETA
        true
        #else
        false
        #endif
    }

    func start() async {
        // The reentrancy guard covers the whole permission/restore window:
        // `startingCapture` is set synchronously before the first await, so
        // a second Start (double tap, Siri route racing a button, scene
        // activation) can never open a second permission prompt or a second
        // session against the same pending state.
        guard storageReady, !busy, !recording, !hasPendingRecording, !startingCapture else { return }
        startingCapture = true
        defer { startingCapture = false }
        working = true
        defer { working = false }
        // C7 low-storage preflight: refuse before asking for permission or
        // writing a pending row / part directory when free space is already
        // below the safety reserve. A missing capacity reading never blocks.
        if let warning = Self.captureStoragePreflightWarning() {
            storagePreflightWarning = warning
            status = warning
            return
        }
        storagePreflightWarning = nil
        cancelRestoreRecaps()
        // C5 capture priority: suspend queued import transcription
        // synchronously at the moment capture is requested. Recording
        // never waits for a job; the job's claim is released (no failure)
        // by the scheduler as it unwinds, and stop()/activation reschedule.
        suspendImportScheduler()
        // A queued/in-flight Qwen summary must not compete with capture; the
        // durable work item stays persisted and resumes after the stop.
        postTranscriptionTask?.cancel()
        guard await AVAudioApplication.requestRecordPermission() else {
            microphonePermissionDenied = true
            status = "Microphone permission was denied. Allow microphone access in Settings, then start again."
            scheduleImportScheduler()
            wakePostTranscriptionWork()
            return
        }
        do {
            var updated = store
            if let createdAt = try fileDateIfPresent(audio) {
                updated.pending = Self.pendingWithDurableIdentities(PendingRecording(id: UUID(), createdAt: createdAt))
                try persist(updated, meetingRowsChanged: false)
                status = "An earlier recording is available for retry or deletion."
                scheduleImportScheduler()
                wakePostTranscriptionWork()
                return
            }
            #if PERSONAL_BETA
            // C3: every engine records into the durable part store (15-minute
            // parts under the persisted capture-source ID) instead of one
            // growing `sample.caf`. The engine is frozen on the row here, so
            // Apple English/Mandarin and Polyglot-Lion restore and transcribe
            // with the engine the user actually started. Legacy pending rows
            // keep the old single-file path untouched.
            if Self.partCaptureAvailable {
                var newPending = PendingRecording(id: UUID(), createdAt: Date())
                // Frozen at start, exactly like the CAF path.
                newPending.engine = SpeechEngineSettings.shared.engine
                newPending.captureStorage = .parts
                newPending = Self.pendingWithDurableIdentities(newPending)
                updated.pending = newPending
                try persist(updated, meetingRowsChanged: false)
                guard let captureSourceID = newPending.captureSourceID else {
                    throw ProbeError("The recording has no durable capture-source identity.")
                }
                let capture = PartAudioRecorder(
                    captureSourceID: captureSourceID.uuidString,
                    storageReserveBytes: HootzStoragePolicy.safetyReserveBytes
                )
                // The callback runs on the recorder's serial queue. Only
                // terminal states matter here; hop to the main actor and
                // verify identity before touching controller state.
                capture.onStateChange = { [weak self, weak capture] snapshot in
                    guard let capture, snapshot.state == .finished || snapshot.state == .failed else { return }
                    Task { @MainActor in
                        guard let self, self.partRecorder === capture else { return }
                        self.finishPartCapture(
                            capture, interrupted: false, initialStatus: snapshot
                        )
                    }
                }
                do {
                    // Same optional C2 timer, now enforced on captured frames
                    // so paused time does not consume the explicit budget.
                    try capture.start(
                        durationLimit: recordingTimerEnabled
                            ? Double(recordingLimitMinutes) * 60
                            : nil
                    )
                } catch {
                    // Nothing durable was created for this session unless the
                    // writer adopted an earlier partial. Only clear the row
                    // when recovery positively proves there is no audio; an
                    // unreadable directory keeps pending for recovery.
                    let recoveredFrames: Int?
                    if let recovery = try? CapturePartStore.recover(
                        captureSourceID: captureSourceID.uuidString
                    ) {
                        recoveredFrames = recovery.totalRecoveredFrames
                    } else {
                        recoveredFrames = nil
                    }
                    if recoveredFrames == 0, store.pending?.id == newPending.id {
                        var cleared = store
                        cleared.pending = nil
                        try? persist(cleared, meetingRowsChanged: false)
                    }
                    throw error
                }
                partRecorder = capture
                paused = false
                microphonePermissionDenied = false
                storagePreflightWarning = nil
                status = "Recording…"
                installCaptureNotifications(for: capture)
                #if canImport(MLXAudioSTT)
                startCheckpointTimerIfNeeded()
                #endif
                #if canImport(FluidAudio)
                startParakeetCheckpointTimerIfNeeded()
                #endif
                #if HOOTZ_LIVE_ACTIVITY
                liveActivityCaptureStarted()
                #endif
                return
            }
            #endif
            try AVAudioSession.sharedInstance().setCategory(.record, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            var newPending = PendingRecording(id: UUID(), createdAt: Date())
            // The engine is frozen at start so later retries and the automatic
            // foreground resume never re-read the (possibly changed) setting.
            newPending.engine = SpeechEngineSettings.shared.engine
            // Durable capture-source and transcription-work identities are
            // allocated once here, with the row's first persist, and never
            // reassigned for the life of the session.
            updated.pending = Self.pendingWithDurableIdentities(newPending)
            try persist(updated, meetingRowsChanged: false)
            let nextRecorder = try AVAudioRecorder(url: audio, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16
            ])
            guard nextRecorder.prepareToRecord() else { throw ProbeError("Could not prepare the audio file.") }
            #if PERSONAL_BETA
            // Lock-safe while writing: an open file keeps recording when the
            // device locks, and a closed file is protected at rest.
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: audio.path
            )
            // The timed stop arrives through the retained delegate bridge,
            // installed before record(forDuration:) so it cannot be missed.
            let identity = ObjectIdentifier(nextRecorder)
            let bridge = RecorderEventBridge { [weak self] successfully in
                // Ignore stale callbacks: stop() clears `recorder` first, and a
                // replaced recorder has a different identity.
                guard let self, let current = self.recorder,
                    ObjectIdentifier(current) == identity else { return }
                self.recorderDidFinish(successfully: successfully)
            }
            nextRecorder.delegate = bridge
            recorderEventBridge = bridge
            // C2: no arbitrary timed stop unless the optional timer was
            // explicitly armed. Both paths keep the same delegate, pending
            // row, and checkpoint wiring.
            let started: Bool
            if recordingTimerEnabled {
                started = nextRecorder.record(forDuration: Double(recordingLimitMinutes) * 60)
            } else {
                started = nextRecorder.record()
            }
            guard started else { throw ProbeError("Recorder did not start.") }
            #else
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: audio.path)
            guard nextRecorder.record() else { throw ProbeError("Recorder did not start.") }
            #endif
            recorder = nextRecorder
            paused = false
            microphonePermissionDenied = false
            status = "Recording…"
            #if PERSONAL_BETA && canImport(MLXAudioSTT)
            startCheckpointTimerIfNeeded()
            #endif
            #if PERSONAL_BETA && canImport(FluidAudio)
            startParakeetCheckpointTimerIfNeeded()
            #endif
            #if HOOTZ_LIVE_ACTIVITY
            liveActivityCaptureStarted()
            #endif
        } catch {
            #if PERSONAL_BETA
            recorderEventBridge = nil
            #endif
            try? AVAudioSession.sharedInstance().setActive(false)
            status = "Recording failed: \(error.localizedDescription)"
            scheduleImportScheduler()
            wakePostTranscriptionWork()
        }
    }

    /// Stops a manual, timed, or interrupted recording. Build 4 keeps the
    /// audio on disk for the manual transcription flow; Build 6
    /// (PERSONAL_BETA) additionally starts the automatic transcription.
    func stop(interrupted: Bool = false) {
        // C3 parts capture: finish through the part writer, then verify the
        // durable parts before touching the pending row.
        if let capture = partRecorder {
            finishPartCapture(capture, interrupted: interrupted, initialStatus: capture.status)
            return
        }
        guard let recorder else { return }
        // Finish works from the paused state too: the recorder still owns
        // the session and the pending row throughout a pause.
        recorder.stop()
        self.recorder = nil
        paused = false
        #if PERSONAL_BETA
        #if canImport(MLXAudioSTT)
        checkpointTimer?.invalidate()
        checkpointTimer = nil
        #endif
        #if canImport(FluidAudio)
        parakeetCheckpointTimer?.invalidate()
        parakeetCheckpointTimer = nil
        #endif
        recorderEventBridge = nil
        #endif
        #if HOOTZ_LIVE_ACTIVITY
        liveActivityCaptureEnded(reason: liveActivityStopReason(interrupted: interrupted))
        #endif
        try? AVAudioSession.sharedInstance().setActive(false)

        #if PERSONAL_BETA
        // Defer before probing the file: while the device is locked, the
        // protected file's attributes can throw, but a recorder that just
        // stopped is known to have an unsaved pending row. The foreground
        // retry in resumeAutomaticTranscription() verifies before reading.
        let deferred = UIApplication.shared.applicationState != .active
            && hasPendingRecording && store.pending?.transcriptSaved != true
        if deferred { awaitingAutomaticTranscription = true }
        #endif

        do {
            if try fileDateIfPresent(audio) != nil {
                status = interrupted ? "Recording interrupted. Partial audio is available." : "Recording stopped. Audio is ready for transcription."
                #if PERSONAL_BETA
                // Best-effort post-stop protection upgrade; if this fails
                // while locked, a closed completeUnlessOpen file is already
                // protected at rest.
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete], ofItemAtPath: audio.path
                )
                #endif
            } else {
                var updated = store
                updated.pending = nil
                try persist(updated, meetingRowsChanged: false)
                status = "No audio was saved."
                #if PERSONAL_BETA
                awaitingAutomaticTranscription = false
                #endif
            }
        } catch {
            status = "Could not verify the recording: \(error.localizedDescription)"
        }

        #if PERSONAL_BETA
        if deferred, hasPendingRecording {
            status = "Recording stopped while Hootz was inactive. It will transcribe when you reopen the app."
        } else {
            scheduleAutomaticTranscription()
        }
        #endif
        // C5 drain trigger: capture priority ends at stop, so queued
        // import work suspended for this recording may resume now. The
        // scheduler's own gates keep it out while deferred/inactive.
        scheduleImportScheduler()
        wakePostTranscriptionWork()
    }

    // MARK: - C3 part-capture lifecycle (durable capture source)

    /// Receives every part-capture stop: manual Finish, the optional timer,
    /// an interruption, or a recorder failure. Finalizes the writer and
    /// verifies the durable parts before touching pending state; only after
    /// that does it schedule transcription. A failure is kept distinct from
    /// a normal stop, and an unverifiable/unreadable capture keeps its
    /// pending row for recovery instead of being cleared.
    private func finishPartCapture(
        _ capture: PartAudioRecorder,
        interrupted: Bool,
        initialStatus: PartAudioRecorderStatus
    ) {
        // One winner only: a timed stop callback racing a tap on Finish must
        // never finalize (or transcribe) the same capture twice.
        guard partRecorder === capture else { return }
        partRecorder = nil
        paused = false
        partPauseStartedAt = nil
        removeCaptureNotifications()
        #if PERSONAL_BETA && canImport(MLXAudioSTT)
        checkpointTimer?.invalidate()
        checkpointTimer = nil
        #endif
        #if PERSONAL_BETA && canImport(FluidAudio)
        parakeetCheckpointTimer?.invalidate()
        parakeetCheckpointTimer = nil
        #endif

        var finalStatus = initialStatus
        if interrupted, finalStatus.state == .running {
            // Flush accepted audio first so the interruption gap is durable.
            capture.handleInterruption(began: true)
            finalStatus = capture.status
        }
        switch finalStatus.state {
        case .running, .pausedForPrivacy, .interrupted:
            do { finalStatus = try capture.finish() }
            catch { finalStatus = capture.status }
        default:
            break
        }
        let lowStorageStop = finalStatus.stopReason == .lowStorage
        #if PERSONAL_BETA && HOOTZ_LIVE_ACTIVITY
        let reason: RecordingActivityManager.FinishReason
        if finalStatus.state == .failed || interrupted || lowStorageStop {
            reason = .interrupted
        } else if finalStatus.stopReason == .limitReached {
            reason = .timedOut
        } else {
            reason = .stopped
        }
        liveActivityCaptureEnded(reason: reason)
        #endif
        try? AVAudioSession.sharedInstance().setActive(false)

        let failed = finalStatus.state == .failed
        let limitReached = finalStatus.stopReason == .limitReached
        // Defer before probing: while the app is inactive the protected parts
        // may not be readable yet. The foreground retry verifies before use.
        let deferred = UIApplication.shared.applicationState != .active
            && hasPendingRecording && store.pending?.transcriptSaved != true
        if deferred { awaitingAutomaticTranscription = true }
        if failed {
            // A capture the recorder itself marked failed must never be
            // auto-transcribed (and later cleaned up) on a foreground resume.
            // Clear the session-only flag *before* any fallible persist so a
            // failed state write cannot resurrect the automatic path. The
            // pending row and its audio stay for an explicit manual retry.
            awaitingAutomaticTranscription = false
        }

        guard let pendingRow = store.pending, pendingRow.usesPartStorage else { return }
        do {
            let recovery = try captureRecovery(for: pendingRow)
            let finalCapturedSeconds = max(0, finalStatus.capturedSeconds)
            var events: [CaptureGapEvent] = []
            if failed {
                events.append(CaptureGapEvent(
                    kind: .failure, at: Date(), capturedSeconds: finalCapturedSeconds
                ))
            }
            if interrupted,
               pendingRow.captureGaps?.last?.kind != .interruption {
                events.append(CaptureGapEvent(
                    kind: .interruption, at: Date(), capturedSeconds: finalCapturedSeconds
                ))
            }
            if limitReached {
                events.append(CaptureGapEvent(
                    kind: .timedStop, at: Date(), capturedSeconds: finalCapturedSeconds
                ))
            }

            if recovery.totalRecoveredFrames > 0 {
                // C5 capture handoff: cancel the live Polyglot pending task
                // before parking. This function runs synchronously on the
                // main actor, so no window checkpoint can interleave with
                // the atomic park+detach persist below; after detach, the
                // task's own pending-ID guards reject any late write, and
                // its completion paths can never reach clearAudio() for
                // audio the queue now owns.
                #if PERSONAL_BETA && canImport(MLXAudioSTT)
                polyglotTask?.cancel()
                #endif
                #if PERSONAL_BETA && canImport(FluidAudio)
                parakeetTask?.cancel()
                #endif
                var parked: TranscriptionJob?
                do {
                    parked = try parkPartCaptureJob(
                        pendingID: pendingRow.id, additionalCaptureGaps: events
                    )
                } catch {
                    // Atomicity: a thrown park changed nothing durable —
                    // the same pending row is intact for the fallback
                    // below (e.g. locked storage retries on unlock via
                    // restore()'s recovery handoff).
                    parked = nil
                }
                if parked != nil {
                    // Pending detached + job queued in one transaction.
                    // The scheduler (not the live pending paths) owns this
                    // audio now; a failed capture parks as a failed job.
                    if failed {
                        status = "Recording failed: \(finalStatus.lastErrorDescription ?? "the capture stopped unexpectedly"). Captured audio was preserved for retry."
                    } else if lowStorageStop {
                        status = deferred
                            ? "Recording stopped safely because free space is running low. Captured audio is preserved and will transcribe when you reopen the app."
                            : "Recording stopped safely because free space is running low. Captured audio is preserved and queued for transcription."
                    } else if deferred {
                        status = "Recording stopped while Hootz was inactive. It will transcribe when you reopen the app."
                    } else {
                        status = interrupted
                            ? "Recording interrupted. Partial audio is available."
                            : "Recording stopped. Audio is ready for transcription."
                    }
                    scheduleImportScheduler()
                } else {
                    // Fallback (park returned nil on recomputed zero frames,
                    // or threw): stamp the pending row exactly as before
                    // this slice and keep the existing automatic/manual
                    // pending flows. Files stay put either way.
                    var updated = store
                    if var row = updated.pending, row.id == pendingRow.id {
                        row.recordedSampleCount = recovery.totalRecoveredFrames
                        row.partCaptureFinished = true
                        if !events.isEmpty {
                            row.captureGaps = (row.captureGaps ?? []) + events
                        }
                        updated.pending = row
                        try persist(updated, meetingRowsChanged: false)
                    }
                    if failed {
                        status = "Recording failed: \(finalStatus.lastErrorDescription ?? "the capture stopped unexpectedly"). Captured audio was preserved for retry."
                    } else if lowStorageStop {
                        status = deferred
                            ? "Recording stopped safely because free space is running low. Captured audio is preserved and will transcribe when you reopen the app."
                            : "Recording stopped safely because free space is running low. Captured audio is preserved and is being transcribed."
                        if !deferred {
                            scheduleAutomaticTranscription()
                            scheduleImportScheduler()
                        }
                    } else if deferred {
                        status = "Recording stopped while Hootz was inactive. It will transcribe when you reopen the app."
                    } else {
                        status = interrupted
                            ? "Recording interrupted. Partial audio is available."
                            : "Recording stopped. Audio is ready for transcription."
                        scheduleAutomaticTranscription()
                        scheduleImportScheduler()
                    }
                }
            } else {
                // Zero recoverable frames is positive evidence, not a guess:
                // no pending row is kept for audio that was never written.
                var updated = store
                updated.pending = nil
                try persist(updated, meetingRowsChanged: false)
                awaitingAutomaticTranscription = false
                if failed {
                    status = "Recording failed before any audio was saved: \(finalStatus.lastErrorDescription ?? "unknown error")."
                } else if lowStorageStop {
                    status = "Recording stopped because free space ran low before any audio was saved."
                } else {
                    status = interrupted
                        ? "Recording interrupted before any audio was saved."
                        : "No audio was saved."
                }
            }
        } catch {
            // Never clear pending on an unverified/unreadable capture: keep it
            // and say so. Cleanup stays blocked until recovery succeeds.
            status = "Recording stopped, but its saved parts could not be verified or the state saved: \(error.localizedDescription)"
        }
        // C7: the early-warning snapshot must reflect the audio this capture
        // just wrote (or failed to finish writing) before the next start.
        scheduleStorageRefresh()
        wakePostTranscriptionWork()
    }

    /// Persists one explicit capture event (privacy pause, interruption,
    /// route change, timed stop, failure) on the pending row. Best-effort:
    /// a failed write must never break the live capture itself. Returns
    /// whether the event reached the durable pending row.
    @discardableResult
    private func appendCaptureGap(_ event: CaptureGapEvent) -> Bool {
        guard let pending = store.pending, pending.usesPartStorage else { return false }
        var updated = store
        var row = pending
        row.captureGaps = (row.captureGaps ?? []) + [event]
        updated.pending = row
        do {
            try persist(updated, meetingRowsChanged: false)
            return true
        } catch {
            return false
        }
    }

    /// Removes the resume gap event just stamped before a resume attempt when
    /// the recorder refused to resume, so a later successful resume does not
    /// count the pause twice.
    private func rollbackCaptureGap(_ event: CaptureGapEvent) {
        guard var row = store.pending, row.usesPartStorage,
              var gaps = row.captureGaps, gaps.last == event else { return }
        gaps.removeLast()
        row.captureGaps = gaps.isEmpty ? nil : gaps
        var updated = store
        updated.pending = row
        try? persist(updated, meetingRowsChanged: false)
    }

    /// Recovery for a parts-backed pending row, addressed by the *persisted*
    /// capture-source identity. Corrupt sequences surface as thrown errors
    /// (never a shifted timeline), and the caller keeps pending on failure.
    private func captureRecovery(for pending: PendingRecording) throws -> CaptureRecovery {
        guard let captureSourceID = pending.captureSourceID else {
            throw ProbeError("The pending recording has no durable capture-source identity.")
        }
        return try CapturePartStore.recover(captureSourceID: captureSourceID.uuidString)
    }

    /// One frozen logical timeline over the recovered parts. While a capture
    /// is live only atomically committed parts are included (the open partial
    /// may rotate); after it stops the remaining partial is frozen and safe
    /// to read.
    private func frozenPartReader(for pending: PendingRecording) throws -> CapturePartReader {
        let recovery = try captureRecovery(for: pending)
        return try CapturePartReader(recovery: recovery, includeInprogress: !recording)
    }

    /// Forwards the system interruption/route callbacks that the C2 path does
    /// not observe to the live part recorder. Each observer re-checks that
    /// the recorder is still the current one, so a finished capture can never
    /// receive a stale callback.
    private func installCaptureNotifications(for capture: PartAudioRecorder) {
        removeCaptureNotifications()
        let center = NotificationCenter.default
        let interruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self, weak capture] note in
            guard let self, let capture, self.partRecorder === capture,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                guard capture.status.state == .running else { return }
                capture.handleInterruption(began: true)
                let captured = max(0, capture.status.capturedSeconds)
                self.appendCaptureGap(CaptureGapEvent(
                    kind: .interruption, at: Date(), capturedSeconds: captured
                ))
                self.status = "Recording interrupted by the system. Captured audio is preserved."
            case .ended:
                guard capture.status.state == .interrupted else { return }
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                    .contains(.shouldResume)
                if shouldResume {
                    // Stamp the resume gap (captured offset + reliable
                    // monotonic pause duration) BEFORE the recorder starts
                    // writing post-resume audio; roll it back if resume fails.
                    let before = capture.status
                    let duration = capture.currentPauseDurationUntilNow()
                    let event = CaptureGapEvent(
                        kind: .interruptionResume,
                        at: Date(),
                        seconds: duration,
                        capturedSeconds: max(0, before.capturedSeconds)
                    )
                    let persisted = self.appendCaptureGap(event)
                    capture.handleInterruptionEnded(shouldResume: true)
                    if capture.status.state == .running {
                        if !persisted { self.appendCaptureGap(event) }
                        if self.partRecorder === capture { self.status = "Recording…" }
                    } else {
                        if persisted { self.rollbackCaptureGap(event) }
                        self.stop(interrupted: true)
                    }
                } else {
                    capture.handleInterruptionEnded(shouldResume: false)
                    self.stop(interrupted: true)
                }
            @unknown default:
                break
            }
        }
        let route = center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self, weak capture] note in
            guard let self, let capture, self.partRecorder === capture else { return }
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            capture.handleRouteChange(reason: String(raw))
            self.appendCaptureGap(CaptureGapEvent(
                kind: .routeChange,
                at: Date(),
                capturedSeconds: max(0, capture.status.capturedSeconds)
            ))
        }
        captureNotificationTokens = [interruption, route]
    }

    private func removeCaptureNotifications() {
        for token in captureNotificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        captureNotificationTokens = []
    }

    #if PERSONAL_BETA
    /// C2 pause-for-privacy. The recorder and the audio session stay owned
    /// by this session (a Start is still blocked, Finish still works), but
    /// the recorder stops writing audio and all live inference is gated
    /// off, so nothing is captured or transcribed during the pause. The
    /// lock-screen card is dismissed for the pause: it must not claim the
    /// microphone is live when it is not.
    func pauseForPrivacy() {
        // C3 parts capture: the recorder removes the tap, stops the engine and
        // flushes pre-pause audio before returning, so nothing captured after
        // this call is ever written. The same single timeline resumes later.
        if let capture = partRecorder {
            guard !paused else { return }
            do {
                try capture.pauseForPrivacy()
            } catch {
                status = "Could not pause the capture: \(error.localizedDescription)"
                return
            }
            paused = true
            let pausedAt = Date()
            partPauseStartedAt = pausedAt
            appendCaptureGap(CaptureGapEvent(
                kind: .privacyPause,
                at: pausedAt,
                capturedSeconds: max(0, capture.status.capturedSeconds)
            ))
            #if canImport(MLXAudioSTT)
            checkpointTimer?.invalidate()
            checkpointTimer = nil
            #endif
            #if canImport(FluidAudio)
            parakeetCheckpointTimer?.invalidate()
            parakeetCheckpointTimer = nil
            #endif
            #if HOOTZ_LIVE_ACTIVITY
            liveActivityCapturePaused()
            #endif
            status = "Paused for privacy — no audio is being captured. Resume or Finish when you're ready."
            return
        }
        guard let recorder, !paused else { return }
        recorder.pause()
        paused = true
        #if canImport(MLXAudioSTT)
        // No checkpoint wake-ups while paused: the file length is frozen,
        // so nothing is eligible and no inference runs against the
        // incomplete pause state.
        checkpointTimer?.invalidate()
        checkpointTimer = nil
        #endif
        #if canImport(FluidAudio)
        parakeetCheckpointTimer?.invalidate()
        parakeetCheckpointTimer = nil
        #endif
        #if HOOTZ_LIVE_ACTIVITY
        liveActivityCapturePaused()
        #endif
        status = "Paused for privacy — no audio is being captured. Resume or Finish when you're ready."
    }

    /// C2 resume from pause-for-privacy. Resumes the same recorder writing
    /// to the same file, so one session keeps one timeline. `record()` on a
    /// paused recorder is the documented resume path (append to the same
    /// URL); when the optional timer is armed, the remaining budget is
    /// computed from the audio already written so the total captured audio
    /// still respects the explicit limit. AVAudioRecorder pause/resume
    /// appending and `currentTime` pause semantics still need device
    /// validation (see the report).
    func resume() {
        // C3 parts capture: same writer, same part timeline; the recorder
        // keeps its captured-frame duration budget across the pause, so paused
        // wall-clock time never consumes the optional timer.
        if let capture = partRecorder {
            guard paused else { return }
            // Stamp the resume gap (captured offset + reliable monotonic
            // pause duration) BEFORE resuming capture writes, so the wall-
            // clock conversion survives termination right after resume.
            let before = capture.status
            let duration = capture.currentPauseDurationUntilNow()
            let resumeEvent = CaptureGapEvent(
                kind: .privacyResume,
                at: Date(),
                seconds: duration,
                capturedSeconds: max(0, before.capturedSeconds)
            )
            let persisted = appendCaptureGap(resumeEvent)
            do {
                try capture.resume()
            } catch {
                if persisted { rollbackCaptureGap(resumeEvent) }
                status = "Could not resume recording. It stays paused — you can still Finish."
                return
            }
            paused = false
            partPauseStartedAt = nil
            if !persisted { appendCaptureGap(resumeEvent) }
            #if canImport(MLXAudioSTT)
            startCheckpointTimerIfNeeded()
            #endif
            #if canImport(FluidAudio)
            startParakeetCheckpointTimerIfNeeded()
            #endif
            #if HOOTZ_LIVE_ACTIVITY
            liveActivityCaptureResumed()
            #endif
            status = "Recording…"
            return
        }
        guard let recorder, paused else { return }
        let resumed: Bool
        if recordingTimerEnabled {
            let limitSeconds = Double(recordingLimitMinutes) * 60
            let remaining = max(limitSeconds - recorder.currentTime, 0)
            resumed = remaining > 0 && recorder.record(forDuration: remaining)
        } else {
            resumed = recorder.record()
        }
        guard resumed else {
            // Never leave the UI claiming a resumed capture that failed:
            // keep the paused state (still owned, still finishable).
            status = "Could not resume recording. It stays paused — you can still Finish."
            return
        }
        paused = false
        #if canImport(MLXAudioSTT)
        startCheckpointTimerIfNeeded()
        #endif
        #if canImport(FluidAudio)
        startParakeetCheckpointTimerIfNeeded()
        #endif
        #if HOOTZ_LIVE_ACTIVITY
        liveActivityCaptureResumed()
        #endif
        status = "Recording…"
    }
    #endif

    #if PERSONAL_BETA
    /// Main-actor landing point for delegate events from the current
    /// recorder: the duration limit elapsed, or the recorder stopped itself
    /// with an error. Routed through stop() so timed stops behave exactly like
    /// manual stops; failures keep the interrupted (partial audio) path.
    private func recorderDidFinish(successfully: Bool) {
        #if HOOTZ_LIVE_ACTIVITY
        // Only non-manual stops reach here (stop() clears `recorder` first,
        // so the bridge's identity guard drops manual-stop callbacks), so a
        // successful finish is the timed limit, not a guess.
        liveActivityTimedStop = true
        #endif
        stop(interrupted: !successfully)
    }

    #if HOOTZ_LIVE_ACTIVITY
    /// Current capture id, or nil when not actively recording (a pending row
    /// without a running recorder is never reported). The root can validate a
    /// Live Activity Stop intent against the live capture.
    var currentRecordingID: UUID? { recording ? store.pending?.id : nil }

    /// Set by recorderDidFinish before routing through stop(); cleared on
    /// start so it describes only the most recent stop.
    private var liveActivityTimedStop = false

    /// Called only after record()/record(forDuration:) succeeded and
    /// `recorder` is assigned. Uses the pending row's id/createdAt and the
    /// actual chosen duration; when the optional timer is off there is no
    /// auto-stop date, so the card counts elapsed capture with no end bound
    /// and never claims a limit that does not exist.
    private func liveActivityCaptureStarted() {
        #if PERSONAL_BETA
        guard let pending = store.pending else { return }
        liveActivityTimedStop = false
        let autoStopsAt = recordingTimerEnabled
            ? pending.createdAt.addingTimeInterval(Double(recordingLimitMinutes) * 60)
            : .distantFuture
        RecordingActivityManager.shared.captureStarted(
            recordingID: pending.id,
            startedAt: pending.createdAt,
            autoStopsAt: autoStopsAt
        )
        #endif
    }

    /// Manual → .stopped, interrupted → .interrupted; timed is reported only
    /// when the delegate-observed flag says the duration limit fired.
    private func liveActivityStopReason(interrupted: Bool) -> RecordingActivityManager.FinishReason {
        let timed = liveActivityTimedStop
        liveActivityTimedStop = false
        if interrupted { return .interrupted }
        if timed { return .timedOut }
        return .stopped
    }

    private func liveActivityCaptureEnded(reason: RecordingActivityManager.FinishReason) {
        RecordingActivityManager.shared.captureEnded(reason: reason)
    }

    /// C2: the card must not claim live capture during a pause, so it is
    /// ended with the honest `.paused` reason (no audio is being captured).
    private func liveActivityCapturePaused() {
        RecordingActivityManager.shared.captureEnded(reason: .paused)
    }

    /// C2: capture resumed, so the card is shown again for the same capture
    /// id (the manager had ended it on pause, so this is a fresh request,
    /// not a duplicate). Elapsed keeps the pending row's original start.
    private func liveActivityCaptureResumed() {
        #if PERSONAL_BETA
        guard let pending = store.pending else { return }
        let autoStopsAt = recordingTimerEnabled
            ? pending.createdAt.addingTimeInterval(Double(recordingLimitMinutes) * 60)
            : .distantFuture
        RecordingActivityManager.shared.captureStarted(
            recordingID: pending.id,
            startedAt: pending.createdAt,
            autoStopsAt: autoStopsAt
        )
        #endif
    }
    #endif

    /// Schedules the automatic transcription. The enqueued task is guarded by
    /// the pending row's id, so it can never act on a different pending
    /// recording.
    private func scheduleAutomaticTranscription() {
        guard UIApplication.shared.applicationState == .active,
            !busy, !recording,
            let pending = store.pending, !pending.transcriptSaved,
            // Automatic only: a capture the recorder marked failed stays
            // pending and untouched until the user explicitly retries.
            !pending.hasCaptureFailure
        else { return }
        #if canImport(MLXAudioSTT)
        if pending.engine == .polyglotLion {
            schedulePolyglotTranscription()
            return
        }
        #endif
        #if canImport(FluidAudio)
        if pending.engine == .parakeetUltra {
            scheduleParakeetTranscription()
            return
        }
        #endif
        awaitingAutomaticTranscription = false
        // Name the engine this capture will actually run with: its frozen
        // engine, or — for a legacy nil-engine row — the exact setting
        // `transcribe()` resolves it to. Never a guessed/other engine.
        let engine = pending.engine ?? SpeechEngineSettings.shared.engine
        status = "Recording stopped. Transcribing with \(engine.displayName)…"
        let pendingID = pending.id
        Task {
            guard store.pending?.id == pendingID, store.pending?.transcriptSaved != true else { return }
            await transcribe()
        }
    }

    /// Wakes live work and resumes a stopped Polyglot recording after relaunch.
    func resumeAutomaticTranscription() {
        guard UIApplication.shared.applicationState == .active else { return }
        #if canImport(MLXAudioSTT)
        if !polyglotForeground { liveDecodeRetryAfter = .distantPast }
        polyglotForeground = true
        #endif
        #if canImport(FluidAudio)
        if !parakeetForeground { parakeetLiveDecodeRetryAfter = .distantPast }
        parakeetForeground = true
        #endif
        guard storageReady else { return }
        // C5: activation is the import scheduler's resume entry point —
        // it recovers abandoned claims and resumes durable checkpoints
        // independently of whether a pending recording also resumes below.
        // U5: a user pause is respected across activation — the flag is only
        // set when catch-up is not deliberately paused, and the loop refuses
        // to claim while paused either way.
        importSchedulerForeground = !catchUpPaused
        wakePostTranscriptionWork()
        if !catchUpPaused { scheduleImportScheduler() }
        if recording {
            #if canImport(MLXAudioSTT)
            schedulePolyglotTranscription()
            #endif
            #if canImport(FluidAudio)
            scheduleParakeetTranscription()
            #endif
            return
        }
        guard let pending = store.pending, !pending.transcriptSaved else {
            awaitingAutomaticTranscription = false
            return
        }
        // C3: a persisted capture failure (e.g. converter/overrun/I/O) keeps
        // its audio for manual retry, but automatic resume must never read it
        // and then clean it up as if it were a valid recording.
        if pending.hasCaptureFailure {
            awaitingAutomaticTranscription = false
            status = "The earlier recording failed; its captured audio was kept for manual retry or deletion."
            return
        }
        // Old nil-engine rows stay manual unless a deferred flag was set.
        guard awaitingAutomaticTranscription || pending.engine == .polyglotLion
            || pending.engine == .parakeetUltra else { return }
        do {
            if pending.usesPartStorage {
                // C3: verify the durable parts by the persisted capture
                // source. Missing/inaccessible parts are not guessed from
                // sample.caf: zero recovered frames is the only cleared case.
                let recovery = try captureRecovery(for: pending)
                guard recovery.totalRecoveredFrames > 0 else {
                    var updated = store
                    updated.pending = nil
                    try persist(updated, meetingRowsChanged: false)
                    awaitingAutomaticTranscription = false
                    status = "No audio was saved."
                    return
                }
            } else {
                guard try fileDateIfPresent(audio) != nil else {
                    var updated = store
                    updated.pending = nil
                    try persist(updated, meetingRowsChanged: false)
                    awaitingAutomaticTranscription = false
                    status = "No audio was saved."
                    return
                }
                // Retry the post-stop protection upgrade that may have failed
                // while the device was locked.
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete], ofItemAtPath: audio.path
                )
            }
        } catch {
            status = "Could not verify the recording: \(error.localizedDescription)"
            return
        }
        #if canImport(MLXAudioSTT)
        // An Apple asset check may still be running at scene activation.
        // Polyglot has its own task and doesn't need those assets.
        if pending.engine == .polyglotLion {
            schedulePolyglotTranscription()
            return
        }
        #endif
        #if canImport(FluidAudio)
        if pending.engine == .parakeetUltra {
            scheduleParakeetTranscription()
            return
        }
        #endif
        scheduleAutomaticTranscription()
    }

    func pauseAutomaticTranscription() {
        cancelRestoreRecaps()
        cancelTargetedRecapRefresh()
        postTranscriptionTask?.cancel()
        #if canImport(MLXAudioSTT)
        polyglotForeground = false
        polyglotTask?.cancel()
        #endif
        #if canImport(FluidAudio)
        parakeetForeground = false
        parakeetTask?.cancel()
        parakeetCheckpointTimer?.invalidate()
        parakeetCheckpointTimer = nil
        #endif
        // C5: deactivation suspends import work cooperatively; the
        // claimed job is released without failure as the loop unwinds.
        importSchedulerForeground = false
        suspendImportScheduler()
    }

    #if canImport(MLXAudioSTT) || canImport(FluidAudio)
    private func availableAudioSampleCount() throws -> Int {
        let file = try AVAudioFile(forReading: audio)
        let format = file.fileFormat
        guard format.sampleRate == Self.audioSampleRate, format.channelCount == 1,
            format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM, file.length >= 0 else {
            throw ProbeError("The recording is not 16 kHz mono PCM.")
        }
        return Int(file.length)
    }

    /// Frames available on the pending row's storage, in the same global
    /// captured-frame coordinate the transcription cursor uses. Parts rows
    /// address only atomically committed parts while recording and the frozen
    /// partial after capture stops; CAF rows keep the single-file check.
    private func availableCapturedFrames(for pending: PendingRecording) throws -> Int {
        if pending.usesPartStorage {
            return try frozenPartReader(for: pending).totalFrames
        }
        return try availableAudioSampleCount()
    }
    #endif

    #if canImport(MLXAudioSTT)
    private var canRunPolyglot: Bool {
        polyglotForeground && UIApplication.shared.applicationState == .active
    }

    private func schedulePolyglotTranscription() {
        guard canRunPolyglot, polyglotTask == nil, let pending = store.pending,
            pending.engine == .polyglotLion, !pending.transcriptSaved,
            !paused,
            !recording || Date() >= liveDecodeRetryAfter else { return }
        polyglotTask = Task { [weak self] in
            guard let self else { return }
            await self.runPolyglotTranscription(pendingID: pending.id)
            self.polyglotTask = nil
            // C5: live-pending work is out of the way; queued jobs whose
            // Polyglot windows gate on this task may proceed.
            self.scheduleImportScheduler()
            // A quick unlock may arrive while the cancelled task is unwinding.
            if Task.isCancelled {
                self.schedulePolyglotTranscription()
            }
        }
    }

    private func runPolyglotTranscription(pendingID: UUID) async {
        let started = Date()
        do {
            if !recording {
                // The frozen pending engine, named exactly — no hard-code.
                let engineName = store.pending?.engine?.displayName
                    ?? SpeechEngineKind.polyglotLion.displayName
                status = "Transcribing with \(engineName)…"
            }
            while true {
                try await decodePolyglotWindows(pendingID: pendingID)
                guard !recording else { return }
                try Task.checkCancellation()
                guard canRunPolyglot, let pending = store.pending, pending.id == pendingID else { return }
                // Stop can land as a live pass reaches its boundary.
                guard (pending.transcribedSampleCount ?? 0) == (try availableCapturedFrames(for: pending)) else { continue }
                let pass = MeetingTranscriptPass(
                    locale: "auto", seconds: Date().timeIntervalSince(started),
                    text: (pending.transcribedLines ?? []).joined(separator: "\n")
                )
                // U3: diarization is acoustic, not linguistic, so the Polyglot
                // transcript gets the same anonymous turns the Apple pass would.
                // It reads the frozen part timeline; a legacy single-file row
                // has no such reader and stays unnamed rather than guessing.
                status = "Identifying speakers…"
                let speakerRun = await speakerTurnRun(
                    for: [pass],
                    reader: try? frozenPartReader(for: pending)
                ) { [weak self] fraction in
                    self?.publishDiarizationProgress(fraction)
                }
                try saveTranscript([pass], pendingID: pendingID, speakerRun: speakerRun)
                await PolyglotTranscriber.shared.unload()
                if let note = speakerRun.note { status = note }
                return
            }
        } catch is CancellationError {
            // If this session handed off to the queue (pending detached,
            // job queued), the scheduler owns the status now — a cancelled
            // live task must not overwrite it.
            if !recording, currentTranscriptionJob(pendingID) == nil {
                status = "Transcription will resume when you reopen Hootz."
            }
        } catch {
            await PolyglotTranscriber.shared.unload()
            if currentTranscriptionJob(pendingID) == nil {
                status = "Transcription incomplete; temporary audio was kept for retry. \(error.localizedDescription)"
                liveDecodeRetryAfter = Date().addingTimeInterval(60)
            }
            // Else: the unwinding live task's late failure (pending-ID
            // guards already prevented any late cursor write, transcript
            // commit, or audio cleanup for the queued session).
        }
    }

    /// Before Stop, only complete 15-minute ranges are eligible. After Stop,
    /// the same loop continues through the final flushed frame.
    private func decodePolyglotWindows(pendingID: UUID) async throws {
        let gate: @Sendable () async -> Bool = { [weak self] in
            await self?.canRunPolyglot == true
        }
        while let pending = store.pending, pending.id == pendingID, !pending.transcriptSaved {
            try Task.checkCancellation()
            guard canRunPolyglot else { throw CancellationError() }
            let cursor = pending.transcribedSampleCount ?? 0
            // A frozen bounded reader for parts rows (committed parts only
            // while live; the final frozen partial after Stop), or the CAF
            // file length. The reader is rebuilt each pass so newly committed
            // parts become visible; committed parts never change bytes.
            let partReader: CapturePartReader?
            let available: Int
            if pending.usesPartStorage {
                let reader = try frozenPartReader(for: pending)
                partReader = reader
                available = reader.totalFrames
            } else {
                partReader = nil
                available = try availableAudioSampleCount()
            }
            guard cursor >= 0, cursor <= available else {
                throw ProbeError("Recorded audio is shorter than the saved transcription position.")
            }
            let boundary = recording
                ? (available / Self.transcriptionSliceSampleCount) * Self.transcriptionSliceSampleCount
                : available
            guard cursor < boundary else { return }
            let windowEnd = min(cursor + PolyglotTranscriber.windowSampleLimit, boundary)
            // Bounded ≤25 s window; the range is a global captured-frame range
            // for both storage kinds, so segment stamps keep their meaning.
            let result: PolyglotTranscriber.Result
            if let partReader {
                result = try await PolyglotTranscriber.shared.transcribeWindow(
                    partReader: partReader, samples: cursor..<windowEnd, mayRun: gate)
            } else {
                result = try await PolyglotTranscriber.shared.transcribeWindow(
                    audioFile: audio, samples: cursor..<windowEnd, mayRun: gate)
            }
            try Task.checkCancellation()
            guard canRunPolyglot else { throw CancellationError() }
            guard var pendingRow = store.pending, pendingRow.id == pendingID,
                (pendingRow.transcribedSampleCount ?? 0) == cursor, !pendingRow.transcriptSaved else {
                throw ProbeError("The pending recording changed during transcription.")
            }
            var updated = store
            var lines = pendingRow.transcribedLines ?? []
            for segment in result.segments {
                let flat = segment.text.split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                guard !flat.isEmpty else { continue }
                let start = CMTime(seconds: segment.startSeconds, preferredTimescale: 16_000)
                let end = CMTime(seconds: segment.endSeconds, preferredTimescale: 16_000)
                lines.append(rangeStamp(for: CMTimeRange(start: start, end: end)) + flat)
            }
            pendingRow.transcribedLines = lines
            pendingRow.transcribedSampleCount = windowEnd
            pendingRow.recordedSampleCount = max(available, pendingRow.recordedSampleCount ?? 0)
            updated.pending = pendingRow
            try persist(updated, meetingRowsChanged: false)
            if windowEnd == boundary {
                polyglotLog.info("Transcript committed through sample \(windowEnd, privacy: .public); recording: \(self.recording, privacy: .public)")
            }
        }
    }
    #endif

    #if canImport(FluidAudio)
    private var canRunParakeet: Bool {
        parakeetForeground && UIApplication.shared.applicationState == .active
    }

    private func scheduleParakeetTranscription() {
        guard canRunParakeet, parakeetTask == nil, let pending = store.pending,
            pending.engine == .parakeetUltra, !pending.transcriptSaved,
            !paused,
            !recording || Date() >= parakeetLiveDecodeRetryAfter else { return }
        parakeetTask = Task { [weak self] in
            guard let self else { return }
            await self.runParakeetTranscription(pendingID: pending.id)
            self.parakeetTask = nil
            self.scheduleImportScheduler()
            if Task.isCancelled {
                self.scheduleParakeetTranscription()
            }
        }
    }

    private func runParakeetTranscription(pendingID: UUID) async {
        let started = Date()
        do {
            if !recording {
                let engineName = store.pending?.engine?.displayName
                    ?? SpeechEngineKind.parakeetUltra.displayName
                status = "Transcribing with \(engineName)…"
            }
            while true {
                try await decodeParakeetWindows(pendingID: pendingID)
                guard !recording else { return }
                try Task.checkCancellation()
                guard canRunParakeet, let pending = store.pending, pending.id == pendingID else { return }
                guard (pending.transcribedSampleCount ?? 0) == (try availableCapturedFrames(for: pending)) else { continue }
                let pass = MeetingTranscriptPass(
                    locale: "auto", seconds: Date().timeIntervalSince(started),
                    text: (pending.transcribedLines ?? []).joined(separator: "\n")
                )
                status = "Identifying speakers…"
                let speakerRun = await speakerTurnRun(
                    for: [pass],
                    reader: try? frozenPartReader(for: pending)
                ) { [weak self] fraction in
                    self?.publishDiarizationProgress(fraction)
                }
                try saveTranscript([pass], pendingID: pendingID, speakerRun: speakerRun)
                await ParakeetUltraTranscriber.shared.unload()
                if let note = speakerRun.note { status = note }
                return
            }
        } catch is CancellationError {
            if !recording, currentTranscriptionJob(pendingID) == nil {
                status = "Transcription will resume when you reopen Hootz."
            }
        } catch {
            await ParakeetUltraTranscriber.shared.unload()
            if currentTranscriptionJob(pendingID) == nil {
                status = "Transcription incomplete; temporary audio was kept for retry. \(error.localizedDescription)"
                parakeetLiveDecodeRetryAfter = Date().addingTimeInterval(60)
            }
        }
    }

    /// Same window/cursor/checkpoint contract as `decodePolyglotWindows`, but
    /// driven by `ParakeetUltraTranscriber`.
    private func decodeParakeetWindows(pendingID: UUID) async throws {
        let gate: @Sendable () async -> Bool = { [weak self] in
            await self?.canRunParakeet == true
        }
        while let pending = store.pending, pending.id == pendingID, !pending.transcriptSaved {
            try Task.checkCancellation()
            guard canRunParakeet else { throw CancellationError() }
            let cursor = pending.transcribedSampleCount ?? 0
            let partReader: CapturePartReader?
            let available: Int
            if pending.usesPartStorage {
                let reader = try frozenPartReader(for: pending)
                partReader = reader
                available = reader.totalFrames
            } else {
                partReader = nil
                available = try availableAudioSampleCount()
            }
            guard cursor >= 0, cursor <= available else {
                throw ProbeError("Recorded audio is shorter than the saved transcription position.")
            }
            let boundary = recording
                ? (available / Self.transcriptionSliceSampleCount) * Self.transcriptionSliceSampleCount
                : available
            guard cursor < boundary else { return }
            let windowEnd = min(cursor + ParakeetUltraTranscriber.windowSampleLimit, boundary)
            let result: ParakeetUltraTranscriber.Result
            if let partReader {
                result = try await ParakeetUltraTranscriber.shared.transcribeWindow(
                    partReader: partReader, samples: cursor..<windowEnd, mayRun: gate)
            } else {
                result = try await ParakeetUltraTranscriber.shared.transcribeWindow(
                    audioFile: audio, samples: cursor..<windowEnd, mayRun: gate)
            }
            try Task.checkCancellation()
            guard canRunParakeet else { throw CancellationError() }
            guard var pendingRow = store.pending, pendingRow.id == pendingID,
                (pendingRow.transcribedSampleCount ?? 0) == cursor, !pendingRow.transcriptSaved else {
                throw ProbeError("The pending recording changed during transcription.")
            }
            var updated = store
            var lines = pendingRow.transcribedLines ?? []
            for segment in result.segments {
                let flat = segment.text.split(whereSeparator: \.isNewline)
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                guard !flat.isEmpty else { continue }
                let start = CMTime(seconds: segment.startSeconds, preferredTimescale: 16_000)
                let end = CMTime(seconds: segment.endSeconds, preferredTimescale: 16_000)
                lines.append(rangeStamp(for: CMTimeRange(start: start, end: end)) + flat)
            }
            pendingRow.transcribedLines = lines
            pendingRow.transcribedSampleCount = windowEnd
            pendingRow.recordedSampleCount = max(available, pendingRow.recordedSampleCount ?? 0)
            updated.pending = pendingRow
            try persist(updated, meetingRowsChanged: false)
            if windowEnd == boundary {
                parakeetLog.info("Transcript committed through sample \(windowEnd, privacy: .public); recording: \(self.recording, privacy: .public)")
            }
        }
    }
    #endif

    /// Persists a generated meeting summary with the same atomic, protected
    /// write as the rest of the store. Never changes the saved title — the
    /// summary is shown as a header above the transcript.
    func saveSummary(_ summary: String, for id: UUID, citations: [Int]? = nil) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ProbeError("The generated summary is empty.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        var updated = store
        updated.meetings[index].summary = trimmed
        updated.meetings[index].summaryCitations = citations?.isEmpty == false ? citations : nil
        try persist(updated)
    }

    // MARK: - Extractive key points (Build 25)

    /// The deterministic, model-free "Key points" for one stored meeting.
    ///
    /// Synchronous: MMR over `LexicalEmbedder`, which needs no asset, no
    /// network, and no async, so the same transcript always yields the same
    /// bullets. This is the fallback (and the harness) path; the shipping
    /// key-points call is `refreshKeyPoints`, which prefers the multilingual
    /// MiniLM embedder and lands here whenever that model is unavailable.
    /// Nothing is rephrased — each bullet is a stored transcript sentence plus
    /// the segment ids, stamp, and speaker it came from. Read-only: this does
    /// not touch storage (see `saveKeyPoints`).
    func extractiveSummary(_ id: UUID) -> [ExtractiveBullet] {
        guard let meeting = store.meetings.first(where: { $0.id == id }) else { return [] }
        return Self.lexicalKeyPoints(for: meeting)
    }

    /// The deterministic lexical computation for a meeting value the caller
    /// already holds. Kept as the explicit fallback seam: no model, no network,
    /// no async, reproducible on every device and launch.
    nonisolated static func lexicalKeyPoints(for meeting: MeetingRecord) -> [ExtractiveBullet] {
        ExtractiveSummarizer.summarize(
            segments: meeting.segments,
            embed: LexicalEmbedder()
        ).bullets
    }

    /// Persists an already-computed extractive summary with the same atomic,
    /// protected write as the rest of the store.
    ///
    /// Returns whether anything was written: an identical array is a no-op, so
    /// opening a meeting (or re-running after a correction that changed
    /// nothing) cannot churn the library. An empty array is stored as-is
    /// rather than cleared to nil — "ran and found nothing" is a different
    /// fact from "never computed", and the UI says which one it is.
    @discardableResult
    func saveKeyPoints(_ bullets: [ExtractiveBullet], for id: UUID) throws -> Bool {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        guard store.meetings[index].keyPoints != bullets else { return false }
        var updated = store
        updated.meetings[index].keyPoints = bullets
        try persist(updated)
        return true
    }

    /// Reuses completed analysis (including an empty result) for unchanged
    /// evidence. The lexical pass runs on a worker; only the store owner can
    /// commit its result.
    @discardableResult
    func refreshKeyPoints(for id: UUID) async -> [ExtractiveBullet] {
        guard storageReady, let meeting = store.meetings.first(where: { $0.id == id }) else {
            return []
        }
        let input = KeyPointInput(meeting)
        let stored = meeting.keyPoints ?? []
        if meeting.keyPoints != nil, completedKeyPoints[id] == input { return stored }
        guard !Task.isCancelled, !recording, activeKeyPointScans[id] != input else { return stored }
        activeKeyPointScans[id] = input
        defer {
            if activeKeyPointScans[id] == input { activeKeyPointScans[id] = nil }
        }
        let bullets = await Task.detached(priority: .utility) {
            let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "Library Performance")
            let interval = signposter.beginInterval("Extract meeting key points", id: signposter.makeSignpostID())
            defer { signposter.endInterval("Extract meeting key points", interval) }
            return Self.lexicalKeyPoints(for: meeting)
        }.value
        guard storageReady, let current = store.meetings.first(where: { $0.id == id }) else { return [] }
        guard !Task.isCancelled, !recording, KeyPointInput(current) == input else {
            return current.keyPoints ?? []
        }
        do {
            try saveKeyPoints(bullets, for: id)
            if completedKeyPoints.count >= 32, completedKeyPoints[id] == nil {
                completedKeyPoints.removeAll(keepingCapacity: true)
            }
            completedKeyPoints[id] = input
        } catch {
            // A failed write leaves the previously stored key points (or none)
            // authoritative; the computed value is still returned so the
            // caller can display it, but nothing is claimed to be saved.
            return bullets
        }
        return bullets
    }

    /// Persists freshly proposed, already-verified action items with the
    /// same atomic, protected write as the rest of the store. Regeneration
    /// never replaces confirmed items: they keep their stable ids, and only
    /// unconfirmed proposals give way to the new pass.
    ///
    /// Build 24 (M3): the merge itself is `ActionItemTriage.plan`, which keeps
    /// a confirmed item's identity (id, confirmation, completion) and turns a
    /// same-subject item with a different deadline or an explicit cancellation
    /// cue into a review flag on that confirmed item instead of a silent
    /// duplicate.
    func saveActionItems(_ items: [ProposedActionItem], for id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        var updated = store
        updated.meetings[index].actionItems = ActionItemTriage.plan(
            existing: updated.meetings[index].actionItems ?? [],
            proposed: items
        )
        try persist(updated)
    }

    /// Maps reconciled downstream occurrences onto unconfirmed, cited action
    /// items. Open/pending/blocked/decided become tasks; done/cancelled are
    /// history (kept as evidence, not shown as current work). The subject is
    /// the verbatim trigger line — a usable provisional label, never reworded.
    private static func actionItems(from occurrences: [DownstreamWriteback.Occurrence]) -> [ProposedActionItem] {
        occurrences.compactMap { occurrence in
            let text = occurrence.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            switch occurrence.state {
            case .open, .blocked, .pending, .decided:
                return ProposedActionItem(
                    id: UUID(), text: text, evidence: text,
                    sourceID: occurrence.segmentID, sourceText: text,
                    confirmed: false
                )
            case .done, .cancelled:
                return nil
            }
        }
    }

    /// The evidence-ready callback: once a source's change scan is fully
    /// covered, reconcile its observations and write the resulting tasks into
    /// the meeting's action items. Idempotent — `ActionItemTriage.plan` merges
    /// by subject, so a re-fire never duplicates.
    func applyDownstreamEvidence(sourceID: String) async {
        guard DownstreamService.isEnabled else { return }
        guard sourceID.hasPrefix("meeting."),
              let meetingID = UUID(uuidString: String(sourceID.dropFirst("meeting.".count))) else { return }
        let coverage = await DownstreamService.shared.coverage(sourceID: sourceID)
        guard coverage.total > 0, coverage.done >= coverage.total else { return }
        let occurrences = await DownstreamService.shared.occurrences(sourceID: sourceID)
        guard !occurrences.isEmpty else { return }
        let items = Self.actionItems(from: occurrences)
        guard !items.isEmpty else { return }
        try? saveActionItems(items, for: meetingID)
    }

    /// Local confirmation: marks one suggestion confirmed so regeneration
    /// keeps it. Never runs the model. Confirming also clears any review flag:
    /// the founder has now looked at the changed deadline or cancellation.
    func confirmActionItem(meetingID: UUID, itemID: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        guard let meetingIndex = updated.meetings.firstIndex(where: { $0.id == meetingID }),
              let itemIndex = updated.meetings[meetingIndex].actionItems?.firstIndex(where: { $0.id == itemID })
        else { return }
        updated.meetings[meetingIndex].actionItems?[itemIndex].confirmed = true
        updated.meetings[meetingIndex].actionItems?[itemIndex].review = nil
        try persist(updated)
    }

    /// Reversible done state (M3). Never runs the model and never touches the
    /// citation, so a completed item keeps its evidence and can be reopened.
    /// Only a confirmed item can be completed: a suggestion the founder never
    /// accepted is not work yet.
    func setActionItemCompleted(meetingID: UUID, itemID: UUID, completed: Bool) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        guard let meetingIndex = updated.meetings.firstIndex(where: { $0.id == meetingID }),
              let itemIndex = updated.meetings[meetingIndex].actionItems?.firstIndex(where: { $0.id == itemID }),
              updated.meetings[meetingIndex].actionItems?[itemIndex].confirmed == true
        else { return }
        updated.meetings[meetingIndex].actionItems?[itemIndex].completed = completed ? true : nil
        try persist(updated)
    }

    /// Local dismissal: removes one suggestion from this meeting. An
    /// explicit user dismissal is the only path that removes a confirmed
    /// item; corrections and regenerations never delete it silently.
    func dismissActionItem(meetingID: UUID, itemID: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        guard let meetingIndex = updated.meetings.firstIndex(where: { $0.id == meetingID })
        else { return }
        updated.meetings[meetingIndex].actionItems?.removeAll { $0.id == itemID }
        try persist(updated)
    }

    /// Persists an already-merged list of person references for one meeting.
    /// The LLM produces the candidates and the deterministic union (speaker
    /// names / mentioned signals) is applied by the caller in MeetingSummary;
    /// this only writes the final list. An empty list is stored as nil.
    func savePersonReferences(_ references: [PersonReference], for id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        var updated = store
        updated.meetings[index].personReferences = references.isEmpty ? nil : references
        try persist(updated)
    }

    /// Persists merged calendar-event suggestions, preserving any confirmed or
    /// dismissed state already stored. The caller supplies the LLM proposal;
    /// this reuses `EventSuggestionPlanner.plan` so a regeneration never
    /// silently overwrites a founder's confirmation or dismissal.
    func saveCalendarEventSuggestions(_ events: [CalendarEventSuggestion], for id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = store.meetings.firstIndex(where: { $0.id == id }) else {
            throw ProbeError("That meeting is no longer available.")
        }
        let existing = store.meetings[index].calendarEventSuggestions ?? []
        let merged = EventSuggestionPlanner.plan(existing: existing, proposed: events)
        guard merged != existing else { return }
        var updated = store
        updated.meetings[index].calendarEventSuggestions = merged.isEmpty ? nil : merged
        try persist(updated)
    }

    // MARK: - Calendar-event suggestions (M7)

    /// Deterministic event candidates for one stored meeting. Runs on open (and
    /// after a correction) like key points: pure, synchronous, no model. A
    /// second run with an unchanged transcript writes nothing, so opening a
    /// meeting cannot churn the library. Suggestions are reviewable only — no
    /// calendar access is requested and nothing is written outside Hootz.
    @discardableResult
    func refreshCalendarEventSuggestions(for id: UUID, force: Bool = false) async -> [CalendarEventSuggestion] {
        guard storageReady else { return [] }
        guard let meeting = store.meetings.first(where: { $0.id == id }) else { return [] }
        let calendar = Calendar.current
        let now = Date()
        let input = EventScanInput(passes: meeting.passes, referenceDate: meeting.createdAt, calendar: calendar)
        let stored = meeting.calendarEventSuggestions ?? []
        if !force, let completed = completedEventScans[id], completed.input == input,
           now >= completed.scannedAt, now < completed.expiresAt {
            return stored
        }
        guard !recording, activeEventScans[id] != input else { return stored }
        activeEventScans[id] = input
        defer {
            if activeEventScans[id] == input { activeEventScans[id] = nil }
        }
        let proposed = await Task.detached(priority: .utility) {
            let signposter = OSSignposter(subsystem: "com.hootz.gate0probe", category: "Library Performance")
            let interval = signposter.beginInterval("Scan meeting events", id: signposter.makeSignpostID())
            defer { signposter.endInterval("Scan meeting events", interval) }
            return EventSuggestionPlanner.suggestions(
                from: CommitmentSpotter.spotEvents(
                    in: meeting.segments,
                    referenceDate: meeting.createdAt,
                    now: now,
                    calendar: calendar
                )
            )
        }.value
        guard storageReady, let index = store.meetings.firstIndex(where: { $0.id == id }) else { return [] }
        let current = store.meetings[index]
        let existing = current.calendarEventSuggestions ?? []
        guard !recording, current.passes == input.passes, current.createdAt == input.referenceDate,
              Calendar.current == calendar else { return existing }
        let merged = EventSuggestionPlanner.plan(existing: existing, proposed: proposed)
        if merged != existing {
            var updated = store
            updated.meetings[index].calendarEventSuggestions = merged.isEmpty ? nil : merged
            do {
                try persist(updated)
            } catch {
                return existing
            }
        }
        var expiresAt = calendar.dateInterval(of: .day, for: now)?.end ?? now
        if let firstTimedEvent = proposed.lazy.filter(\.hasTime).compactMap(\.startDate).min() {
            expiresAt = min(expiresAt, firstTimedEvent)
        }
        if completedEventScans.count >= 32, completedEventScans[id] == nil {
            completedEventScans.removeAll(keepingCapacity: true)
        }
        completedEventScans[id] = CompletedEventScan(input: input, scannedAt: now, expiresAt: expiresAt)
        return merged
    }

    /// Local confirmation of one event suggestion. This is a Hootz-side decision
    /// only: no calendar event is created, and adding events to Calendar is a
    /// separate post-release integration.
    func confirmCalendarEventSuggestion(meetingID: UUID, suggestionID: String) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        guard let meetingIndex = updated.meetings.firstIndex(where: { $0.id == meetingID }),
              let index = updated.meetings[meetingIndex]
                  .calendarEventSuggestions?.firstIndex(where: { $0.id == suggestionID })
        else { return }
        updated.meetings[meetingIndex].calendarEventSuggestions?[index].confirmed = true
        updated.meetings[meetingIndex].calendarEventSuggestions?[index].dismissed = false
        try persist(updated)
    }

    /// Local dismissal: the suggestion is kept with `dismissed = true` so a
    /// later deterministic re-scan cannot bring it back. Nothing else is
    /// touched.
    func dismissCalendarEventSuggestion(meetingID: UUID, suggestionID: String) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        var updated = store
        guard let meetingIndex = updated.meetings.firstIndex(where: { $0.id == meetingID }),
              let index = updated.meetings[meetingIndex]
                  .calendarEventSuggestions?.firstIndex(where: { $0.id == suggestionID })
        else { return }
        updated.meetings[meetingIndex].calendarEventSuggestions?[index].dismissed = true
        updated.meetings[meetingIndex].calendarEventSuggestions?[index].confirmed = false
        try persist(updated)
    }

    // MARK: - Memory facts (Build 23)

    /// Reads durable, evidence-cited memory facts from one stored meeting.
    ///
    /// Explicit action only (never on navigation or capture), one fresh model
    /// pass, per-call return value instead of the shared status line, and the
    /// same stale-signature guard as `summarizeMeeting`/`proposeActionItems`:
    /// if the title or any pass changed during the await, the reply is
    /// discarded. Only quote-verified facts reach storage, they arrive
    /// `.suggested`, and `MemoryFactPlanner.plan` merges them, so a second run
    /// cannot duplicate a fact or downgrade a confirmation.
    ///
    /// Returns a per-call notice (never writes `status`). `nil` means the call
    /// was cancelled before it could report anything.
    @discardableResult
    func extractFacts(_ id: UUID) async -> String? {
        guard storageReady else {
            return "Local meeting storage is unavailable, so no memories were read."
        }
        guard !recording else {
            return "Memory extraction skipped while a recording is in progress."
        }
        guard let meeting = meetings.first(where: { $0.id == id }) else {
            return "Memory extraction skipped: that meeting is no longer stored."
        }
        let segments = MeetingSummarizer.sampledSegments(for: meeting)
        guard !segments.isEmpty else {
            return "Memory extraction skipped: the meeting has no transcript text."
        }
        let coverage = MeetingSummarizer.coverage(for: meeting, sampled: segments)
        let snapshot = MeetingSummarizer.signature(for: meeting)
        if Task.isCancelled { return nil }

        let attempt = await MeetingSummaryEngine.extractFacts(
            title: meeting.title,
            segments: segments,
            coverage: coverage,
            meetingID: id,
            language: summaryLanguage.resolved(
                fallback: MeetingSummarizer.promptLanguage(for: segments)
            )
        )
        if attempt.issue == .cancelled { return nil }
        guard attempt.issue == nil, !attempt.facts.isEmpty else {
            let message = attempt.issue?.userMessage(for: .facts)
                ?? "The on-device model proposed no verifiable memories, so none were saved."
            return Self.factsBackendCopy(message, backend: attempt.backend)
        }
        guard !Task.isCancelled else { return nil }

        // Stale guard: an edit, rename, or deletion during the await makes the
        // reply unsafe to attach to this meeting.
        guard let current = meetings.first(where: { $0.id == id }),
              MeetingSummarizer.signature(for: current) == snapshot else {
            return "The transcript changed while reading memories, so that result was discarded."
        }

        let plan = MemoryFactPlanner.plan(existing: facts, incoming: attempt.facts, now: Date())
        guard plan.hasChanges else {
            return "Every memory this meeting supports is already stored."
        }
        do {
            try saveFacts(plan.insertions)
        } catch {
            return "Could not save the memories on-device: \(error.localizedDescription)"
        }

        let added = plan.insertions.count
        var notice = "Added \(added) \(added == 1 ? "memory" : "memories") to review."
        if !plan.duplicates.isEmpty {
            notice += " \(plan.duplicates.count) already known."
        }
        if attempt.rejectedCount > 0 {
            notice += " \(attempt.rejectedCount) proposed \(attempt.rejectedCount == 1 ? "fact was" : "facts were") left out or could not be verified."
        }
        return attempt.backend.annotate(notice) ?? notice
    }

    /// Merges already-validated incoming facts into storage, dropping any
    /// claim already stored in the same source record. Existing facts —
    /// including a confirmation — are never modified, so regeneration is
    /// idempotent.
    func saveFacts(_ incoming: [MemoryFact]) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard !incoming.isEmpty else { return }
        let plan = MemoryFactPlanner.plan(existing: facts, incoming: incoming, now: Date())
        guard plan.hasChanges else { return }
        var updated = store
        updated.facts = plan.resultingFacts
        try persist(updated, meetingRowsChanged: false)
    }

    func confirmFact(_ id: UUID) throws {
        try updateFact(id) { $0.confirming(at: Date()) }
    }

    func rejectFact(_ id: UUID) throws {
        try updateFact(id) { $0.rejecting(at: Date()) }
    }

    /// Explicit reversal of a rejection (or of a confirmation): the fact keeps
    /// its text and citation and returns to review.
    func reopenFact(_ id: UUID) throws {
        try updateFact(id) { $0.reopening(at: Date()) }
    }

    /// Edits the founder-visible wording and category. A derived fact returns
    /// to `.suggested` because the stored words no longer match the span it
    /// cites; the citation itself is never touched.
    func editFact(_ id: UUID, text: String, category: MemoryFactCategory) throws {
        try updateFact(id) { $0.editing(text: text, category: category, at: Date()) }
    }

    /// Explicit deletion of the row (not a review state). Unknown ids are a
    /// no-op, matching the other fact mutators.
    func deleteFact(_ id: UUID) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard facts.contains(where: { $0.id == id }) else { return }
        var updated = store
        updated.facts = MemoryFactPlanner.deleting(id, from: facts)
        if updated.facts?.isEmpty == true { updated.facts = nil }
        try persist(updated, meetingRowsChanged: false)
    }

    /// A founder-authored memory. It enters `.confirmed` regardless of the
    /// chosen bucket: the founder is its source, so there is nothing to review.
    /// Returns the new fact's id, or nil when the claim is already stored in
    /// the same record (or has no usable text).
    @discardableResult
    func addManualFact(
        _ text: String,
        category: MemoryFactCategory = .manual,
        source: MemoryFactSource? = nil
    ) throws -> UUID? {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        let now = Date()
        let draft = MemoryFact(
            category: category,
            text: text,
            source: source,
            state: .confirmed,
            createdAt: now,
            updatedAt: now
        )
        let plan = MemoryFactPlanner.plan(existing: facts, incoming: [draft], now: now)
        guard var fact = plan.insertions.first else { return nil }
        fact.state = .confirmed
        fact.updatedAt = now
        var updated = store
        updated.facts = facts + [fact]
        try persist(updated, meetingRowsChanged: false)
        return fact.id
    }

    /// Applies one value-returning transition from `MemoryFact`. A `nil`
    /// result is a no-op (already in that state, or unchanged), so the store is
    /// not rewritten and `updatedAt` does not churn.
    private func updateFact(_ id: UUID, _ transform: (MemoryFact) -> MemoryFact?) throws {
        guard storageReady else { throw ProbeError("Local meeting storage is unavailable.") }
        guard let index = facts.firstIndex(where: { $0.id == id }) else { return }
        guard let updatedFact = transform(facts[index]) else { return }
        var updated = store
        var list = facts
        list[index] = updatedFact
        updated.facts = list
        try persist(updated, meetingRowsChanged: false)
    }

    /// The issue copy names the on-device model. When the failed reply actually
    /// came from Apple Private Cloud Compute, naming the device would be false.
    /// (Same rule as the summary/action-item entry points, restated here
    /// because that helper is private to MeetingSummary.swift's extension.)
    private static func factsBackendCopy(_ message: String, backend: SummaryBackend) -> String {
        guard backend == .privateCloudCompute else { return message }
        return message.replacingOccurrences(
            of: "on-device model",
            with: "Apple Private Cloud Compute"
        )
    }
    #endif

    func transcribe() async {
        guard storageReady, !busy, !recording, let pending = store.pending, !pending.transcriptSaved else { return }
        let engine = pending.engine ?? SpeechEngineSettings.shared.engine
        if engine == .polyglotLion {
            #if PERSONAL_BETA && canImport(MLXAudioSTT)
            if pending.engine == nil {
                // Legacy row without a frozen engine: `engine` above is the
                // user's current choice, so record exactly that choice —
                // never a hard-coded engine. The fallback and the persisted
                // value can therefore never disagree.
                var updated = store
                updated.pending?.engine = engine
                do {
                    try persist(updated, meetingRowsChanged: false)
                } catch {
                    status = "Could not save transcription settings: \(error.localizedDescription)"
                    return
                }
            }
            schedulePolyglotTranscription()
            await polyglotTask?.value
            #else
            status = "The Polyglot-Lion engine is not included in this build. Temporary audio was kept."
            #endif
            return
        }
        if engine == .parakeetUltra {
            #if PERSONAL_BETA && canImport(FluidAudio)
            if pending.engine == nil {
                // Legacy row without a frozen engine: record exactly the
                // user's current choice, never a hard-coded engine.
                var updated = store
                updated.pending?.engine = engine
                do {
                    try persist(updated, meetingRowsChanged: false)
                } catch {
                    status = "Could not save transcription settings: \(error.localizedDescription)"
                    return
                }
            }
            scheduleParakeetTranscription()
            await parakeetTask?.value
            #else
            status = "The Parakeet Ultra engine is not included in this build. Temporary audio was kept."
            #endif
            return
        }
        working = true
        defer { working = false }
        #if PERSONAL_BETA
        awaitingAutomaticTranscription = false
        #endif
        do {
            var completed: [MeetingTranscriptPass] = []
            // C3: a parts row is read through one frozen, bounded logical
            // timeline. Legacy CAF rows keep the exact AVAudioFile pass.
            let partReader: CapturePartReader?
            if pending.usesPartStorage {
                partReader = try frozenPartReader(for: pending)
            } else {
                partReader = nil
            }
            for locale in appleLocales(for: engine) {
                try Task.checkCancellation()
                // The engine is named here; the pass locale stays recorded
                // on the transcript segment (en-US / zh-CN), not in status.
                status = "Transcribing with \(engine.displayName)…"
                completed.append(try await runPass(locale, parts: partReader))
            }
            try Task.checkCancellation()
            // U3: one diarization pass over the whole frozen timeline, before
            // the transcript commits, so speaker ordinals stay global across
            // every 15-minute part. It never blocks the commit: a failure or a
            // missing model yields no turns plus one honest status line.
            status = "Identifying speakers…"
            let speakerRun = await speakerTurnRun(for: completed, reader: partReader) {
                [weak self] fraction in
                self?.publishDiarizationProgress(fraction)
            }
            try saveTranscript(
                completed, pendingID: pending.id, speakerRun: speakerRun
            )
            if let note = speakerRun.note { status = note }
        } catch {
            status = "Transcription incomplete; temporary audio was kept for retry. \(error.localizedDescription)"
        }
    }

    /// Commits one finished transcript. `speakerRun` is the U3 insertion
    /// point: a diarizer's per-line clusters, already aligned to segment ids,
    /// plus the durable outcome of that pass. An empty run stores no turns at
    /// all (the field stays absent), so an undiarized recording is never
    /// labelled with a guess; a failed or empty pass keeps its honest note on
    /// the meeting. Both the Apple and Polyglot commits pass the same
    /// `OnDeviceSpeakerDiarizer` result; see `collect(_:)` for why the
    /// recognizer itself cannot supply clusters.
    private func saveTranscript(
        _ passes: [MeetingTranscriptPass],
        pendingID: UUID,
        speakerRun: SpeakerTurnRun
    ) throws {
        guard passes.contains(where: { !$0.text.isEmpty }) else { throw ProbeError("No speech was recognized.") }
        guard var pending = store.pending, pending.id == pendingID, !pending.transcriptSaved else {
            throw ProbeError("The pending recording changed before the transcript was saved.")
        }
        let turns = Self.storedSpeakerTurns(from: speakerRun.assignments)
        let evidence = Self.storedSpeakerDiarization(
            speakerRun.evidence(turnCount: turns?.count ?? 0), turns: turns
        )
        var updated = store
        // The capture-source identity is preserved across the commit, so the
        // completed meeting keeps addressing the same capture session the
        // pending row represented (the transcription-work ID stays pending-
        // state-only: the work is finished once the transcript commits).
        let meeting = MeetingRecord(
            id: pending.id, title: "Meeting \(pending.createdAt.formatted(date: .abbreviated, time: .shortened))",
            createdAt: pending.createdAt, passes: passes,
            captureSourceID: pending.captureSourceID,
            captureGaps: pending.captureGaps,
            speakerTurns: turns,
            speakerDiarization: evidence
        )
        updated.meetings.append(meeting)
        pending.transcriptSaved = true
        updated.pending = pending
        #if PERSONAL_BETA
        // Durable summary/title work commits in the same transaction as the
        // transcript; nothing is left to a volatile fire-and-forget Task.
        Self.enqueuePostTranscriptionWork(for: meeting.id, in: &updated)
        #endif
        let affectedRecapDays = Set(DayRecapPlanner.dayKeys(in: [meeting], calendar: .current))
        Self.invalidatingRecaps(forDayKeys: affectedRecapDays, in: &updated)
        try persist(updated)
        // M4: the affected day(s) were invalidated in the source commit and
        // are rebuilt off-main; unrelated days are not rewritten.
        scheduleEditedDayRecapRefresh(dayKeys: affectedRecapDays)
        // C5 drain trigger: live-pending work that kept the import
        // scheduler suspended has finished; let queued imports resume.
        scheduleImportScheduler()
        wakePostTranscriptionWork()
        clearAudio()
    }

    /// Nil when no line was attributed, so no speaker field is written for
    /// recordings without diarization evidence (old and new stores agree).
    private static func storedSpeakerTurns(
        from assignments: [SpeakerClusterAssignment]
    ) -> [SpeakerTurn]? {
        let turns = AnonymousSpeakerTurns.build(assignments)
        return turns.isEmpty ? nil : turns
    }

    /// Makes the durable evidence agree with what is actually stored: the turn
    /// count comes from the committed turns, and a `turnsFound` status without
    /// turns is downgraded rather than allowed to claim labels that do not
    /// exist. Failure statuses keep their honest note and zero turns.
    private static func storedSpeakerDiarization(
        _ evidence: SpeakerDiarizationEvidence?,
        turns: [SpeakerTurn]?
    ) -> SpeakerDiarizationEvidence? {
        guard var evidence else { return nil }
        switch evidence.status {
        case .notRun:
            return nil
        default:
            break
        }
        evidence.turnCount = turns?.count ?? 0
        if evidence.turnCount == 0, evidence.status == .turnsFound {
            evidence.status = .noAttributedSpeech
        }
        return evidence
    }

    // MARK: - U3 on-device speaker turns (FluidAudio, pinned in project.yml)

    /// What one whole-recording diarization attempt produced. `assignments`
    /// carries nil-cluster boundary rows for unattributed lines and excludes
    /// clusters too small to label; `note` is a short, honest status for a run
    /// that produced no turns; `status` is what gets persisted.
    fileprivate struct SpeakerTurnRun: Sendable {
        let assignments: [SpeakerClusterAssignment]
        let note: String?
        let status: SpeakerDiarizationEvidence.Status

        /// Durable evidence for this run, using the number of turns actually
        /// stored. `.notRun` stays nil: a pass that never started must not
        /// claim a result. A cancelled pass is still recorded because the live
        /// commit may already have saved the transcript without turns.
        func evidence(turnCount: Int) -> SpeakerDiarizationEvidence? {
            switch status {
            case .notRun:
                return nil
            default:
                return SpeakerDiarizationEvidence(
                    status: status, turnCount: turnCount, note: note
                )
            }
        }
    }

    fileprivate enum SpeakerDiarizationFailure: Error, Sendable {
        case modelUnavailable
        case audioUnreadable
        case inferenceFailed
        case cancelled
    }

    /// Whole-recording anonymous speaker turns (U3), engine-independent: it
    /// runs on the recorded audio, so the same turns apply to the Apple and
    /// Polyglot transcripts.
    ///
    /// One `DiarizerManager` covers the entire recording and is fed sequential
    /// chunks of the frozen `CapturePartReader` timeline, each with its real
    /// start time as `atTime`. That manager owns the speaker database, which is
    /// what makes slots global: "Speaker 1" in minute 3 and minute 40 are the
    /// same acoustic cluster even though the audio is split into 15-minute
    /// parts on disk. Memory stays at one chunk (10 s ≈ 640 KB of Float plus
    /// the model), no audio is copied or re-encoded, and the loop can stop
    /// between chunks.
    ///
    /// Pinned FluidAudio v0.18.7 semantics this relies on: `atTime` is added to
    /// every internal chunk offset, so returned segment times are already on
    /// the global captured timeline; one manager keeps its `speakerManager`
    /// across calls, so cluster ids stay continuous between external chunks;
    /// and the final chunk is zero-padded to `chunkDuration`, so each returned
    /// span is clamped to the real frames read before it is used. Clamping
    /// never extends a span or invents an end.
    ///
    /// Nothing here invents identity: spans come only from the model, lines are
    /// attributed only on genuine overlap (`SpeakerTurnAlignment`), a cluster
    /// must accumulate real attributed speech before it earns an ordinal, and
    /// every failure returns no turns at all.
    fileprivate enum OnDeviceSpeakerDiarizer {
        /// Kept equal to `DiarizerConfig.chunkDuration` so each manager call
        /// sees exactly one internal chunk and no audio is measured twice.
        static let chunkSeconds = 10.0

        @MainActor
        static func run(
            reader: CapturePartReader,
            segments: [TranscriptSegment],
            onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
        ) async -> SpeakerTurnRun {
            guard reader.totalFrames > 0 else {
                return SpeakerTurnRun(
                    assignments: [],
                    note: "Transcript saved without speaker turns: the recorded audio was empty. Text and timestamps are unaffected.",
                    status: .noAttributedSpeech
                )
            }
            let timed = segments.filter { $0.timing?.start != nil }
            guard !timed.isEmpty else {
                return SpeakerTurnRun(
                    assignments: [],
                    note: "Transcript saved without speaker turns: no transcript line carried a usable time range. Text and timestamps are unaffected.",
                    status: .noAttributedSpeech
                )
            }
            #if canImport(FluidAudio)
            let totalFrames = reader.totalFrames
            let sampleRate = Int(CapturePartStore.sampleRate)
            let diarizerEngine = SpeechEngineSettings.shared.diarizerEngine
            let task: Task<Result<[SpeakerSpan], SpeakerDiarizationFailure>, Never>
            switch diarizerEngine {
            case .fluidDiarizer:
                let chunkSeconds = Self.chunkSeconds
                let chunkFrames = Int(chunkSeconds * CapturePartStore.sampleRate)
                task = Task.detached(priority: .utility) {
                    () -> Result<[SpeakerSpan], SpeakerDiarizationFailure> in
                    do {
                        // Cached after the first download; a missing cache with no
                        // network is an honest "no turns", never a fallback pass.
                        if Task.isCancelled { return .failure(.cancelled) }
                        let models = try await DiarizerModels.downloadIfNeeded()
                        if Task.isCancelled { return .failure(.cancelled) }
                        var config = DiarizerConfig.default
                        config.chunkDuration = Float(chunkSeconds)
                        config.chunkOverlap = 0
                        let manager = DiarizerManager(config: config)
                        manager.initialize(models: models)
                        defer { manager.cleanup() }

                        var spans: [SpeakerSpan] = []
                        var frame = 0
                        while frame < totalFrames {
                            if Task.isCancelled { return .failure(.cancelled) }
                            let end = min(frame + chunkFrames, totalFrames)
                            let samples: [Float]
                            do {
                                samples = try reader.floatSamples(in: frame..<end)
                            } catch {
                                return .failure(.audioUnreadable)
                            }
                            let chunkStart = Double(frame) / Double(sampleRate)
                            let chunkEnd = Double(end) / Double(sampleRate)
                            do {
                                let result = try manager.performCompleteDiarization(
                                    samples, sampleRate: sampleRate, atTime: chunkStart
                                )
                                if Task.isCancelled { return .failure(.cancelled) }
                                for segment in result.segments {
                                    let key = segment.speakerId
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !key.isEmpty else { continue }
                                    let span = SpeakerSpan(
                                        key: key,
                                        start: Double(segment.startTimeSeconds),
                                        end: Double(segment.endTimeSeconds)
                                    )
                                    // The manager's final chunk is zero-padded; keep
                                    // every span inside the frames that really exist.
                                    if let clamped = SpeakerSpanSanitizer.clamped(
                                        span, start: chunkStart, end: chunkEnd
                                    ) {
                                        spans.append(clamped)
                                    }
                                }
                            } catch {
                                return .failure(.inferenceFailed)
                            }
                            frame = end
                            // Honest progress after each real chunk. This is the
                            // only signal the UI gets that a long acoustic pass is
                            // advancing; it is never emitted for work that did not
                            // happen, and it stops as soon as the loop stops.
                            if let onProgress {
                                let fraction = totalFrames > 0
                                    ? Double(frame) / Double(totalFrames)
                                    : 1
                                await onProgress(min(1, max(0, fraction)))
                            }
                        }
                        return .success(spans)
                    } catch {
                        return .failure(.modelUnavailable)
                    }
                }
            case .nemotron3:
                task = Task.detached(priority: .utility) {
                    () -> Result<[SpeakerSpan], SpeakerDiarizationFailure> in
                    do {
                        // Cached after the first download; a missing cache with no
                        // network is an honest "no turns", never a fallback pass.
                        if Task.isCancelled { return .failure(.cancelled) }
                        let config = Nemotron3Config.fast32
                        let models = try await Nemotron3Models.loadFromHuggingFace(config: config)
                        if Task.isCancelled { return .failure(.cancelled) }
                        let diarizer = Nemotron3Diarizer(config: config, models: models)

                        // Nemotron 3 processes the whole recording in one pass;
                        // read the frozen timeline once and hand it to
                        // `processComplete`.
                        let audio: [Float]
                        do {
                            audio = try reader.floatSamples(in: 0..<totalFrames)
                        } catch {
                            return .failure(.audioUnreadable)
                        }
                        if Task.isCancelled { return .failure(.cancelled) }

                        let totalSeconds = Double(totalFrames) / Double(sampleRate)
                        var spans: [SpeakerSpan] = []
                        do {
                            let (probabilities, frameCount) = try diarizer.processComplete(audio)
                            let diarSegments = Nemotron3Diarizer.segments(
                                probabilities: probabilities, frameCount: frameCount
                            )
                            for segment in diarSegments {
                                let span = SpeakerSpan(
                                    key: "speaker-\(segment.speakerIndex)",
                                    start: Double(segment.startSeconds),
                                    end: Double(segment.endSeconds)
                                )
                                // `processComplete` trims to the audio's frame
                                // count, but clamp anyway so no span ever runs
                                // past the recording's real end.
                                if let clamped = SpeakerSpanSanitizer.clamped(
                                    span, start: 0, end: totalSeconds
                                ) {
                                    spans.append(clamped)
                                }
                            }
                        } catch {
                            return .failure(.inferenceFailed)
                        }
                        if Task.isCancelled { return .failure(.cancelled) }
                        if let onProgress { await onProgress(1) }
                        return .success(spans)
                    } catch {
                        return .failure(.modelUnavailable)
                    }
                }
            }
            // `Task.detached` does not inherit cancellation; forward it so a
            // superseded commit stops between chunks instead of running on.
            let outcome = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            switch outcome {
            case .success(let spans):
                let lines = timed.compactMap { segment -> SpeakerLine? in
                    guard let timing = segment.timing else { return nil }
                    return SpeakerLine(
                        id: segment.id, locale: segment.locale, start: timing.start, end: timing.end
                    )
                }
                let assignments = SpeakerTurnAlignment.assignments(spans: spans, lines: lines)
                return SpeakerTurnRun(
                    assignments: assignments,
                    note: nil,
                    status: assignments.contains(where: { $0.cluster != nil })
                        ? .turnsFound : .noAttributedSpeech
                )
            case .failure(.cancelled):
                return SpeakerTurnRun(
                    assignments: [],
                    note: "Transcript saved without speaker turns: speaker identification was stopped before it finished. Text and timestamps are unaffected.",
                    status: .cancelled
                )
            case .failure(.modelUnavailable):
                return SpeakerTurnRun(
                    assignments: [],
                    note: "Transcript saved without speaker turns: the on-device diarization model is not available. Text, timestamps and search are unaffected.",
                    status: .modelUnavailable
                )
            case .failure(.audioUnreadable):
                return SpeakerTurnRun(
                    assignments: [],
                    note: "Transcript saved without speaker turns: the diarization pass could not read the recorded audio. Text and timestamps are unaffected.",
                    status: .audioUnreadable
                )
            case .failure(.inferenceFailed):
                return SpeakerTurnRun(
                    assignments: [],
                    note: "Transcript saved without speaker turns: diarization failed on this device. Text and timestamps are unaffected.",
                    status: .inferenceFailed
                )
            }
            #else
            return SpeakerTurnRun(
                assignments: [],
                note: "Transcript saved without speaker turns: this build has no on-device diarizer. Text and timestamps are unaffected.",
                status: .unsupportedBuild
            )
            #endif
        }
    }

    /// U3: turns for one transcript about to commit. Diarization runs only
    /// after capture has settled and only over the part-based timeline; a
    /// legacy single-file row is skipped rather than read through a second
    /// audio path. The throwaway record exists solely to reuse the one
    /// segment parser (`MeetingRecord.segments`) — it is never persisted.
    fileprivate func speakerTurnRun(
        for passes: [MeetingTranscriptPass],
        reader: CapturePartReader?,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async -> SpeakerTurnRun {
        guard !recording, let reader else {
            return SpeakerTurnRun(assignments: [], note: nil, status: .notRun)
        }
        let parsed = MeetingRecord(id: UUID(), title: "", createdAt: Date(), passes: passes)
        return await OnDeviceSpeakerDiarizer.run(
            reader: reader, segments: parsed.segments, onProgress: onProgress
        )
    }

    /// One honest status line for a diarization pass in flight. Only the whole
    /// percent is named, and the caller assigns it only when it changes, so a
    /// 40-minute recording does not invalidate the view on every chunk. No
    /// animation is added here: Reduce Motion already governs the dock.
    static func diarizationStatus(_ fraction: Double) -> String {
        let clamped = min(max(fraction, 0), 1)
        let percent = Int((clamped * 100).rounded(.down))
        return "Identifying speakers… \(percent)%"
    }

    /// Publishes diarization progress on the shared status line, skipping a
    /// no-op write when the percent has not changed. A capture that started
    /// while this pass was running owns the status line, so progress from a
    /// superseded commit never overwrites "Recording…".
    private func publishDiarizationProgress(_ fraction: Double) {
        guard !recording else { return }
        let text = Self.diarizationStatus(fraction)
        if status != text { status = text }
    }

    func deleteAudio() {
        guard storageReady, !busy, !recording, hasPendingRecording else { return }
        clearAudio()
    }

    private func clearAudio() {
        #if PERSONAL_BETA
        // The temporary audio is gone; nothing is left to transcribe.
        awaitingAutomaticTranscription = false
        #endif
        do {
            // C3: a parts session is cleaned up under its persisted capture
            // source. Cleanup only runs after a durable transcript commit or
            // an explicit user delete, so pending failed audio is preserved.
            if let pending = store.pending, pending.usesPartStorage {
                guard let captureSourceID = pending.captureSourceID else {
                    // Never clear the row while its parts cannot be addressed:
                    // that would orphan audio on disk with no way to retry.
                    throw ProbeError("The pending recording has no durable capture-source identity; its audio was kept.")
                }
                try removePartsDirectory(captureSourceID: captureSourceID.uuidString)
            }
            // The legacy single-file path (or an interrupted older cleanup).
            try removeIfPresent(audio)
            var updated = store
            updated.pending = nil
            try persist(updated, meetingRowsChanged: false)
            status = "Temporary audio deleted."
        } catch {
            status = "Cleanup did not complete: \(error.localizedDescription)"
        }
    }

    /// Removes one capture source's durable part directory. A missing
    /// directory is fine (an earlier cleanup already succeeded); any other
    /// failure keeps the pending row so cleanup can be retried.
    private func removePartsDirectory(captureSourceID: String) throws {
        let directory = try CapturePartStore.partsDirectory(for: captureSourceID)
        do {
            try FileManager.default.removeItem(at: directory)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // Already removed.
        }
    }

    private func transcriber(for requested: Locale) async throws -> (SpeechTranscriber, Locale) {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw ProbeError("No equivalent speech locale.")
        }
        return (SpeechTranscriber(locale: locale, preset: .timeIndexedTranscriptionWithAlternatives), locale)
    }

    private func runPass(
        _ locale: Locale, parts: CapturePartReader?, startFrame: Int = 0
    ) async throws -> MeetingTranscriptPass {
        let (module, resolvedLocale) = try await transcriber(for: locale)
        guard await AssetInventory.status(forModules: [module]) == .installed else {
            throw ProbeError("\(locale.identifier) assets are not installed. Download them online first.")
        }
        let timer = Date()
        let analyzer = SpeechAnalyzer(modules: [module])
        async let text = collect(module)
        do {
            let end: CMTime?
            if let parts {
                // C3 Apple capture: one analyzer consumes a bounded pull
                // stream built from the durable parts, in the format the
                // analyzer advertises. No whole-session buffer, no temporary
                // CAF, and no silence is ever substituted for a failed read.
                end = try await analyze(
                    parts: parts, module: module, analyzer: analyzer, startFrame: startFrame
                )
            } else {
                // Legacy pending rows keep the exact single-file path.
                let input = try AVAudioFile(forReading: audio)
                end = try await analyzer.analyzeSequence(from: input)
            }
            guard let end else {
                throw ProbeError("The recording was empty.")
            }
            try await analyzer.finalizeAndFinish(through: end)
            let finalText = try await text
            return MeetingTranscriptPass(locale: resolvedLocale.identifier, seconds: Date().timeIntervalSince(timer), text: finalText)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    /// Feeds one frozen parts timeline into a single `SpeechAnalyzer` as a
    /// bounded, sample-accurate pull stream. The analyzer's advertised format
    /// is requested with the captured format as the preference; a nil answer
    /// is surfaced, never guessed, and conversion (when needed) is stateful
    /// with priming disabled so each buffer's global start time matches its
    /// own audio.
    private func analyze(
        parts: CapturePartReader,
        module: SpeechTranscriber,
        analyzer: SpeechAnalyzer,
        startFrame: Int = 0
    ) async throws -> CMTime? {
        guard parts.totalFrames > 0 else { throw ProbeError("The recording was empty.") }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [module], considering: CapturePartAnalyzerSource.nativeFormat
        ) else {
            throw ProbeError("The speech analyzer has no compatible audio format for this recording.")
        }
        let source = try CapturePartAnalyzerSource(
            reader: parts, targetFormat: format, startFrame: startFrame
        )
        // Pull-based: the analyzer asks for the next buffer only when it can
        // consume it, so at most one window (plus its converted output) is
        // alive at a time. A read or conversion failure terminates the stream
        // with that error instead of ending it as a clean short input.
        let input = AsyncThrowingStream<AnalyzerInput, any Error>(unfolding: {
            try source.next()
        })
        return try await analyzer.analyzeSequence(input)
    }

    private func collect(_ module: SpeechTranscriber) async throws -> String {
        // U4 confidence finding (Gate 2). Apple's `SpeechTranscriber.Result`
        // can carry per-run confidence: `AttributeScopes.SpeechAttributes
        // .ConfidenceAttribute` (0–1) is present when the transcriber requests
        // `ResultAttributeOption.transcriptionConfidence` and was built with
        // that attribute option. This app keeps only `chunk.text.characters`
        // plus the audio time range, and stores plain stamped lines, so no
        // per-range confidence reaches the library — and older transcripts
        // never had one. Polyglot-Lion's `STTOutput` exposes text, language and
        // a generation length; it exposes no token scores or word alignment
        // (see `PolyglotTranscriber.decode`). Therefore no "unclear" marker is
        // derived automatically here: that would mean inventing certainty the
        // recognizer did not report. Auto-marking needs a transcription-path
        // change (request the attribute, persist a per-line minimum, verify on
        // device) and is deliberately out of this app-side slice; the manual
        // per-line flag in `BetaMeetingView` is the honest fallback.
        var lines: [String] = []
        for try await chunk in module.results where chunk.isFinal {
            let words = String(chunk.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { continue }
            #if PERSONAL_BETA
            // One segment row per final chunk: internal newlines are flattened
            // to spaces so the saved time range maps to exactly one row.
            // U3 gap: Apple's Speech framework (iOS 27 SDK, `SpeechAnalyzer` /
            // `SpeechTranscriber`) gives this app text plus an audio time range
            // and no speaker module, so no cluster exists here and every line
            // leaves the recognizer unattributed. A chunk boundary is *not* a
            // speaker boundary. The turns are added afterwards by
            // `OnDeviceSpeakerDiarizer`, which reads the recorded audio once
            // through `CapturePartReader` and hands aligned clusters to
            // `saveTranscript`; labels are derived there, never guessed here.
            let text = words.split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard !text.isEmpty else { continue }
            lines.append("\(rangeStamp(for: chunk.range))\(text)")
            #else
            let time = CMTimeGetSeconds(chunk.range.start)
            lines.append("[\(time.formatted(.number.precision(.fractionLength(1))))s] \(words)")
            #endif
        }
        return lines.joined(separator: "\n")
    }

    #if PERSONAL_BETA
    /// `[start-ends]` prefix — seconds with one decimal, formatted with
    /// POSIX/invariant numerals so the segment parser and correction keep the
    /// whole range in every device locale. Falls back to a start-only stamp
    /// when the end is invalid, earlier, or rounds to the same value; returns
    /// no prefix when the start itself is invalid (NaN, indefinite, or
    /// negative), leaving untimed text.
    private func rangeStamp(for range: CMTimeRange) -> String {
        func seconds(_ time: CMTime) -> Double? {
            let value = CMTimeGetSeconds(time)
            guard value.isFinite, value >= 0 else { return nil }
            return value
        }
        func stamp(_ value: Double) -> String {
            String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        guard let start = seconds(range.start) else { return "" }
        let startStamp = stamp(start)
        if let end = seconds(CMTimeRangeGetEnd(range)), end > start {
            let endStamp = stamp(end)
            if endStamp != startStamp {
                return "[\(startStamp)-\(endStamp)s] "
            }
        }
        return "[\(startStamp)s] "
    }
    #endif

    // MARK: - C7 storage accounting, early warning, retention and orphan sweep

    /// Filesystem helpers live in `HootzStorageAccounting` so scans run off
    /// the main actor. Every size comes from file attributes only — no audio
    /// file is ever opened or read for accounting.
    private static let storageLog = Logger(subsystem: "com.hootz.gate0probe", category: "c7-storage")

    /// Cached C7 accounting from the most recent `refreshStorageAccounting()`.
    /// Nil until something computes it.
    private(set) var storageReport: StorageAccountingReport?
    /// Last Start refusal caused by the low-storage preflight, or nil after a
    /// later Start passed the preflight. Exposed for the recorder card.
    private(set) var storagePreflightWarning: String?

    /// Cheap attribute-only free-space check used before creating a pending
    /// row or a capture directory. Returns the same warning copy as C7's
    /// cached report so every surface tells one story. An unavailable
    /// capacity reading never invents a refusal.
    private static func captureStoragePreflightWarning() -> String? {
        let capacities = HootzStorageAccounting.volumeCapacities(for: URL.applicationSupportDirectory)
        guard let free = capacities.important ?? capacities.available,
              free < HootzStoragePolicy.safetyReserveBytes else { return nil }
        return "Recording can't start because free space is below the "
            + "\(HootzStoragePolicy.safetyReserveBytes.formatted(.byteCount(style: .file))) safety reserve. "
            + "Remove audio for completed transcriptions or free device space, then try again."
    }

    /// C7 early warning, computed from the cached report and a live low-space
    /// flag from the running recorder (no scan in the computed property), so
    /// the Settings line and recorder card can bind it cheaply. When recording
    /// reaches the reserve the recorder stops safely with captured audio
    /// preserved; this is the early-warning surface.
    var storageEarlyWarningActive: Bool {
        (partRecorder?.status.storageLow ?? false)
            || (storageReport?.isLowStorage ?? false)
            || storagePreflightWarning != nil
    }
    var storageEarlyWarningText: String? {
        if partRecorder?.status.storageLow == true {
            return HootzStoragePolicy.earlyWarningText(reserveBytes: HootzStoragePolicy.safetyReserveBytes)
        }
        if let storagePreflightWarning { return storagePreflightWarning }
        return storageReport?.earlyWarningText
    }

    /// One filesystem + volume scan: audio parts per source directory and
    /// total, staged/committed import originals, the legacy `sample.caf`,
    /// the library SQLite files, and both volume capacities
    /// (`volumeAvailableCapacity` plus `volumeAvailableCapacityForImportantUsage`).
    func storageAccounting() async -> StorageAccountingReport {
        let importStore = audioImportStore
        let legacyAudioURL = audio
        let libraryDirectory = LibraryDatabase.accountingDirectoryURL
        let scan = await Task.detached(priority: .utility) {
            await HootzStorageAccounting.scan(importStore: importStore, libraryDirectory: libraryDirectory)
        }.value
        let legacyBytes = HootzStorageAccounting.fileByteSize(at: legacyAudioURL)
        // Any volume read error is surfaced through the report's nil fields,
        // never as a crash or a fake zero.
        let capacities = HootzStorageAccounting.volumeCapacities(for: libraryDirectory)
        // One attribute pass for every on-device model directory, so Settings
        // and the U1 readiness surface share the same number: Polyglot-Lion's
        // cache, plus FluidAudio's Parakeet Ultra and Nemotron-3 caches.
        let fluidModelsRoot = URL.applicationSupportDirectory
            .appending(path: "FluidAudio/Models", directoryHint: .isDirectory)
        let modelBytes = HootzStorageAccounting.directoryUsage(
            at: PolyglotModel.modelDirectory
        ).byteCount
            + HootzStorageAccounting.directoryUsage(
                at: fluidModelsRoot.appending(path: "parakeet-ultra", directoryHint: .isDirectory)
            ).byteCount
            + HootzStorageAccounting.directoryUsage(
                at: fluidModelsRoot.appending(path: "nemotron-3-diarization", directoryHint: .isDirectory)
            ).byteCount
        return StorageAccountingReport(
            capturePartSources: scan.partSources,
            importUsages: scan.importUsages,
            legacyCAFBytes: legacyBytes,
            librarySQLiteBytes: scan.libraryBytes,
            volumeAvailableBytes: capacities.available,
            volumeImportantUsageBytes: capacities.important,
            modelBytes: modelBytes,
            errors: scan.errors
        )
    }

    /// Recomputes and caches the accounting snapshot. Settings' `.task` and
    /// the post-cleanup refresh call this; the recorder card reads the cache.
    @discardableResult
    func refreshStorageAccounting() async -> StorageAccountingReport {
        let report = await storageAccounting()
        storageReport = report
        if !report.isLowStorage { storagePreflightWarning = nil }
        return report
    }

    // MARK: - U1 readiness

    /// Last readiness snapshot (session-only; nothing durable is written).
    /// The recorder card reads this to say, before recording, exactly what the
    /// selected engine can and cannot do yet.
    private(set) var speechReadiness: SpeechReadinessReport?

    /// Recomputes readiness for every engine and caches it. Callers are the
    /// Settings model section, the recorder card's launch/activation refresh,
    /// and the explicit verify/remove actions.
    @discardableResult
    func refreshSpeechReadiness() async -> SpeechReadinessReport {
        let report = await speechReadinessReport()
        speechReadiness = report
        // Keep the C7 cache in step with the snapshot the UI just showed.
        storageReport = report.storage
        if !report.storage.isLowStorage { storagePreflightWarning = nil }
        return report
    }

    /// Pure-on-demand readiness: asset catalog status for the Apple engines,
    /// disk truth plus in-memory download state for Polyglot-Lion, Apple's
    /// per-locale on-device capability, and the C7 storage report (passed
    /// through for free space and model bytes — no second byte counter).
    func speechReadinessReport() async -> SpeechReadinessReport {
        let settings = SpeechEngineSettings.shared
        let storage = await storageAccounting()
        var engines: [SpeechEngineReadiness] = []

        for engine in SpeechEngineKind.allCases {
            switch engine {
            case .appleEnglish, .appleMandarin:
                let compatibility = SpeechReadiness.appleCompatibility(for: engine)
                var assetsInstalled = false
                var checkFailure: String?
                if let identifier = SpeechReadiness.appleLocaleIdentifier(for: engine) {
                    do {
                        let (module, _) = try await transcriber(for: Locale(identifier: identifier))
                        assetsInstalled = await AssetInventory.status(forModules: [module]) == .installed
                    } catch {
                        checkFailure = error.localizedDescription
                    }
                } else {
                    checkFailure = "no Apple language selected"
                }
                engines.append(SpeechReadiness.apple(
                    engine: engine,
                    compatibility: compatibility,
                    assetsInstalled: assetsInstalled,
                    assetsCheckFailedReason: checkFailure
                ))
            case .polyglotLion:
                engines.append(SpeechReadiness.polyglot(
                    modelState: settings.polyglotModelState,
                    modelBytes: storage.modelBytes,
                    usableFreeBytes: storage.usableFreeBytes
                ))
            case .parakeetUltra:
                engines.append(SpeechReadiness.parakeetUltra(
                    modelState: settings.parakeetUltraModelState,
                    modelBytes: storage.modelBytes,
                    usableFreeBytes: storage.usableFreeBytes
                ))
            }
        }

        return SpeechReadinessReport(
            selected: settings.engine,
            engines: engines,
            storage: storage
        )
    }

    /// Completed jobs whose MeetingRecord commit AND full-frame coverage are
    /// verified — the ONLY jobs whose audio is ever removable (C7). A job
    /// qualifies only when it is `.completed`, carries a `resultMeetingID`,
    /// that meeting exists in the committed library with non-blank transcript
    /// text, the persisted cursor reached the end of the known audio timeline
    /// (`transcriptionJobCoverageIsComplete`), `audioRemovedAt` is unset, and
    /// the user has not explicitly opted into retention (`retainAudio != true`).
    /// `promoteTranscriptionJobResult` writes the meeting row and job completion
    /// in one persist, so a visible completed+meeting pair is verified by
    /// construction; failed, queued, claimed, retry-parked and cancelled jobs
    /// never appear, so these actions can never touch their audio.
    private func isVerifiedCompletedAudioJob(
        _ job: TranscriptionJob,
        automatic: Bool
    ) -> Bool {
        guard job.state == .completed, job.audioRemovedAt == nil, job.retainAudio != true,
              let resultMeetingID = job.resultMeetingID else { return false }
        guard let meeting = store.meetings.first(where: { $0.id == resultMeetingID }),
              meeting.passes.contains(where: {
                  !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return false }
        let total = TranscriptionCatchUpEstimator.totalFrames(for: job)
            ?? (job.locator.kind == .captureParts ? job.locator.totalFrames : nil)
        if let total, total > 0 {
            // Known timeline: only a cursor that reached the end proves full
            // coverage ("some words returned" is never enough).
            guard job.sampleCursor >= total else { return false }
        } else if automatic {
            // No timeline proof: never retire automatically.
            return false
        }
        // Explicit removal keeps its historical legacy allowance when a very
        // old job has no known total; automatic retirement always requires
        // the durable coverage marker and never touches legacy jobs.
        if automatic {
            // Durable coverage proof + conservative legacy rule: jobs written
            // before automatic retirement (no `coverageVerifiedAt`) and jobs
            // with explicit retention are never auto-removed.
            guard job.coverageVerifiedAt != nil,
                  !Self.shouldAutoRetainAudio(for: job) else { return false }
        }
        return true
    }

    private var verifiedCompletedAudioJobs: [TranscriptionJob] {
        guard storageReady else { return [] }
        return transcriptionJobs.filter { isVerifiedCompletedAudioJob($0, automatic: false) }
    }

    /// Durable automatic retirement of temporary audio after a verified,
    /// fully covered transcript. Runs after promotion and on restore (derived
    /// from persisted job+meeting state, so a termination between promotion
    /// and deletion resumes safely). Deletion order mirrors explicit removal:
    /// remove owned directories, then stamp `audioRemovedAt` in one envelope
    /// delta; a failure leaves the job unstamped for the next pass. Explicit
    /// retention (`retainAudio == true`), legacy completed jobs (no coverage
    /// marker), active sibling jobs and shared audio still needed by any
    /// non-retirable job are all left untouched; the legacy `sample.caf` is
    /// never addressed here.
    func retireAutoEligibleCompletedAudio() {
        guard storageReady else { return }
        let candidates = transcriptionJobs.filter {
            isVerifiedCompletedAudioJob($0, automatic: true)
        }
        guard !candidates.isEmpty else { return }
        var stampedAny = false
        for candidate in candidates {
            guard let current = transcriptionJobs.first(where: { $0.id == candidate.id }),
                  isVerifiedCompletedAudioJob(current, automatic: true) else { continue }
            var failures: [String] = []
            for url in removableAudioDirectories(for: current)
            where !isAudioDirectoryNeededByOtherJob(
                url, excluding: current.id, autoRetiring: true
            ) {
                switch HootzStorageAccounting.removeDirectory(at: url) {
                case .removed, .absent:
                    break
                case .failed(let message):
                    failures.append("\(url.lastPathComponent): \(message)")
                }
            }
            if !failures.isEmpty {
                Self.storageLog.error(
                    "Automatic audio retirement deferred for job \(current.id.uuidString, privacy: .public): \(failures.joined(separator: "; "), privacy: .public)"
                )
                continue
            }
            do {
                _ = try updateTranscriptionJob(current.id) { job in
                    job.audioRemovedAt = Date()
                }
                stampedAny = true
            } catch {
                Self.storageLog.error(
                    "Automatic audio retirement could not be recorded for job \(current.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        if stampedAny { scheduleStorageRefresh() }
    }

    /// What "Remove audio for completed transcriptions" would free: one
    /// item per verified-complete job with its per-item name/date and the
    /// on-disk bytes of its audio directories (attributes only; a directory
    /// that is already gone lists zero). Transcripts, summaries, notes and
    /// links always remain.
    func deletableAudioItems() -> [DeletableAudioItem] {
        verifiedCompletedAudioJobs.map { job in
            var bytes: Int64 = 0
            var hasAudio = false
            for url in removableAudioDirectories(for: job) {
                let usage = HootzStorageAccounting.directoryUsage(at: url)
                bytes += usage.byteCount
                if usage.fileCount > 0 { hasAudio = true }
            }
            let isImport = job.locator.kind == .importedAudio
            let title = store.meetings.first(where: { $0.id == job.resultMeetingID })?.title
                ?? (isImport ? "Imported recording" : "Recording")
            return DeletableAudioItem(
                id: job.id,
                kind: isImport ? .imported : .recording,
                meetingTitle: title,
                occurrenceDate: job.occurrenceDate,
                byteCount: bytes,
                hasOnDiskAudio: hasAudio
            )
        }
    }

    /// Removes the listed completed jobs' audio directories — the derived/
    /// normalized capture parts under `HootzCaptureParts` and, for imports,
    /// the committed original candidate under `HootzAudioImports` — and
    /// nothing else. Transcripts are never touched (the meeting row lives in
    /// the library; only directories are deleted). Eligibility is re-checked
    /// against the fresh store per item, so a job that changed state since
    /// the list was shown is skipped, not deleted. Every failure is reported
    /// per item; a job is stamped `audioRemovedAt` (one envelope-delta
    /// persist) only after ALL of its directories are gone or were already
    /// absent, so a partial failure stays listed for a clean retry — never
    /// silently half-done.
    func removeCompletedTranscriptionAudio(jobIDs: [UUID]) -> [AudioRemovalResult] {
        var results: [AudioRemovalResult] = []
        for jobID in jobIDs {
            let displayName = deletableAudioItemDisplayName(jobID: jobID)
            guard let job = verifiedCompletedAudioJobs.first(where: { $0.id == jobID }) else {
                results.append(AudioRemovalResult(jobID: jobID, displayName: displayName, status: .skipped))
                continue
            }
            var freed: Int64 = 0
            var removedAny = false
            var failures: [String] = []
            for url in removableAudioDirectories(for: job)
            where !isAudioDirectoryNeededByOtherJob(url, excluding: job.id) {
                switch HootzStorageAccounting.removeDirectory(at: url) {
                case .removed(let bytes):
                    freed += bytes
                    removedAny = true
                case .absent:
                    break
                case .failed(let message):
                    failures.append("\(url.lastPathComponent): \(message)")
                }
            }
            if !failures.isEmpty {
                results.append(AudioRemovalResult(
                    jobID: jobID, displayName: displayName,
                    status: .failed(failures.joined(separator: "; "))
                ))
                continue
            }
            do {
                _ = try updateTranscriptionJob(jobID) { current in
                    current.audioRemovedAt = Date()
                }
            } catch {
                // The files are gone but the state write failed: report it
                // honestly instead of pretending success. The directories
                // list zero bytes on the next pass, so a retry is safe.
                results.append(AudioRemovalResult(
                    jobID: jobID, displayName: displayName,
                    status: .failed("Audio was removed but the library could not record it: \(error.localizedDescription)")
                ))
                continue
            }
            results.append(AudioRemovalResult(
                jobID: jobID, displayName: displayName,
                status: removedAny ? .removed(freed) : .alreadyGone
            ))
        }
        return results
    }

    /// One job's removable audio directories: the capture-source parts
    /// directory (the original parts for a capture job; the derived
    /// normalized scratch parts for an import) plus the committed import
    /// candidate directory. The legacy `HootzSpeechProbe` directory and the
    /// library database are never addressed from here.
    private func removableAudioDirectories(for job: TranscriptionJob) -> [URL] {
        var urls: [URL] = []
        if let captureSourceID = job.locator.captureSourceID,
           let url = try? CapturePartStore.partsDirectory(for: captureSourceID.uuidString) {
            urls.append(url)
        }
        if let scratchSourceID = job.prepared?.captureSourceID,
           let url = try? CapturePartStore.partsDirectory(for: scratchSourceID.uuidString),
           !urls.contains(url) {
            urls.append(url)
        }
        if let candidateID = job.locator.importCandidateID {
            urls.append(AudioImportStore.defaultRootDirectory
                .appending(path: candidateID.uuidString, directoryHint: .isDirectory))
        }
        return urls
    }

    private func deletableAudioItemDisplayName(jobID: UUID) -> String {
        guard let job = transcriptionJobs.first(where: { $0.id == jobID }) else {
            return "Transcription job"
        }
        if let meetingID = job.resultMeetingID,
           let title = store.meetings.first(where: { $0.id == meetingID })?.title {
            return title
        }
        return job.locator.kind == .importedAudio ? "Imported recording" : "Recording"
    }

    /// Persists the user's explicit retention choice for one job's audio in
    /// one envelope-delta write. `true` excludes the job from every removal
    /// action; `false` records an explicit opt-out. Returns false (and
    /// reports through `status`) when the write failed.
    @discardableResult
    func setTranscriptionAudioRetention(jobID: UUID, retain: Bool) -> Bool {
        do {
            _ = try updateTranscriptionJob(jobID) { current in
                current.retainAudio = retain
            }
            // Opting out of retention on an already verified-complete job
            // allows the durable automatic retirement pass to reclaim it now.
            if !retain { retireAutoEligibleCompletedAudio() }
            return true
        } catch {
            status = "Could not update audio retention: \(error.localizedDescription)"
            return false
        }
    }

    /// Automatic-retirement retention rule. An explicit `true` always retains.
    /// New jobs that carry the durable coverage proof (`coverageVerifiedAt`)
    /// default to retaining only while the user keeps them; unset retention
    /// (`nil`) on such a verified job is the C7 default of removing temporary
    /// audio after the transcript commits. Legacy completed jobs written
    /// before the coverage marker have no proof and are conservatively
    /// retained from automatic deletion (they remain removable explicitly in
    /// Settings, exactly as before).
    static func shouldAutoRetainAudio(for job: TranscriptionJob) -> Bool {
        job.retainAudio == true || job.coverageVerifiedAt == nil
    }

    /// Recompute the cached accounting snapshot without blocking the main
    /// actor. Called right after a capture ends so
    /// `storageEarlyWarningActive` / `storageEarlyWarningText` (the recorder
    /// card's binding surface, exposed for a later slice) reflect the new
    /// audio immediately; Settings uses the awaitable variant.
    func scheduleStorageRefresh() {
        guard storageReady else { return }
        Task { @MainActor in _ = await refreshStorageAccounting() }
    }

    private var orphanSweepRunning = false
    /// Scratch directories the last sweep pass could not remove (locked or
    /// permission trouble); surfaced in Settings — never silent.
    private(set) var lastOrphanSweepFailures: [String] = []

    /// C7 orphan sweep at the end of every successful `restore()`: removes
    /// directories under `HootzCaptureParts` that match NO live pending
    /// capture-source ID and NO job's locator/prepared capture-source ID
    /// (any state — queued work, including audio kept for completed jobs,
    /// stays referenced) and whose last modification predates the 24-hour
    /// age bound. Counts are logged; failures are kept for the UI. Files
    /// (non-directories) and unrecognised names under the root are never
    /// touched, and the sweep never addresses `HootzSpeechProbe` or the
    /// import store.
    private func scheduleOrphanPartSweep() {
        guard storageReady, !orphanSweepRunning else { return }
        var live: Set<String> = []
        if let captureSourceID = store.pending?.captureSourceID {
            live.insert(captureSourceID.uuidString)
        }
        for job in transcriptionJobs {
            // A job stamped `audioRemovedAt` no longer owns its directories:
            // whatever removal left behind is an orphan the sweep may reclaim
            // (after the age bound), so it must not keep the reference alive.
            guard job.audioRemovedAt == nil else { continue }
            if let id = job.locator.captureSourceID { live.insert(id.uuidString) }
            if let id = job.prepared?.captureSourceID { live.insert(id.uuidString) }
        }
        orphanSweepRunning = true
        let root = CapturePartStore.defaultRootDirectory
        Task.detached(priority: .utility) {
            let result = HootzStorageAccounting.sweepOrphanPartDirectories(
                root: root, liveSourceIDs: live, now: Date(),
                minimumAge: HootzStoragePolicy.orphanScratchMinimumAge
            )
            Self.storageLog.info(
                "Orphan part sweep: scanned \(result.scanned), removed \(result.removed), failed \(result.failures.count), live references \(result.liveReferenceCount)"
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.orphanSweepRunning = false
                self.lastOrphanSweepFailures = result.failures
            }
        }
    }
}

// MARK: - C7 storage accounting, retention and orphan sweep support

/// Fixed capacity model behind the C7 estimates. 16 kHz mono Int16 capture
/// is exactly `sampleRate × bytesPerFrame` = 32 000 bytes per recorded
/// second — the same rate `CapturePartStore` writes.
enum HootzStoragePolicy {
    static let recordingBytesPerSecond: Int64 =
        Int64(CapturePartStore.sampleRate) * Int64(CapturePartStore.bytesPerFrame)
    /// Space the estimate refuses to count on and the early warning trips
    /// below. Configurable per build; 500 MB keeps SQLite, WAL growth and
    /// the OS's own headroom working when the user keeps recording.
    static let safetyReserveBytes: Int64 = 500 * 1024 * 1024
    /// Orphan scratch directories younger than this are never swept: a
    /// capture or normalization that started after the in-memory reference
    /// snapshot cannot be older than the bound.
    static let orphanScratchMinimumAge: TimeInterval = 24 * 60 * 60

    /// The single early-warning sentence shared by Settings, the recorder
    /// card and the low-storage preflight/stop paths.
    static func earlyWarningText(reserveBytes: Int64 = safetyReserveBytes) -> String {
        "Free space is below the \(reserveBytes.formatted(.byteCount(style: .file))) reserve. "
            + "Remove audio for completed transcriptions or free device space — recording will stop "
            + "safely before the disk is full, with captured audio preserved."
    }
}

/// One capture-source directory's on-disk usage under `HootzCaptureParts`.
struct CapturePartSourceUsage: Sendable, Equatable, Identifiable {
    let captureSourceID: String
    let byteCount: Int64
    let fileCount: Int
    let lastModified: Date?
    var id: String { captureSourceID }
}

/// One import candidate directory's usage under `HootzAudioImports`,
/// tagged with its durable manifest state.
struct ImportCandidateUsage: Sendable, Equatable, Identifiable {
    let candidateID: String
    let state: AudioImportState
    let byteCount: Int64
    let fileCount: Int
    var id: String { candidateID }
}

/// C7 device + library storage snapshot. All sizes are attribute-derived;
/// the two volume capacities are both reported (plain available and the
/// important-usage figure, which includes space the system can purge for
/// this app) and the recording-time estimate uses important-usage when the
/// system provides it, falling back to plain available.
struct StorageAccountingReport: Sendable, Equatable {
    var capturePartSources: [CapturePartSourceUsage]
    var importUsages: [ImportCandidateUsage]
    var legacyCAFBytes: Int64
    var librarySQLiteBytes: Int64
    var volumeAvailableBytes: Int64?
    var volumeImportantUsageBytes: Int64?
    var safetyReserveBytes: Int64 = HootzStoragePolicy.safetyReserveBytes
    /// Polyglot-Lion files currently on disk (0 when absent). C7 asks for
    /// space by audio, library and model; keeping it in this snapshot means
    /// U1 readiness reads the same number instead of re-counting bytes.
    var modelBytes: Int64 = 0
    var errors: [String]

    var capturePartsTotalBytes: Int64 {
        capturePartSources.reduce(0) { $0 + $1.byteCount }
    }
    var stagedImportsBytes: Int64 {
        importUsages.filter { $0.state == .staged }.reduce(0) { $0 + $1.byteCount }
    }
    var committedImportsBytes: Int64 {
        importUsages.filter { $0.state == .committed }.reduce(0) { $0 + $1.byteCount }
    }
    var audioTotalBytes: Int64 {
        capturePartsTotalBytes + stagedImportsBytes + committedImportsBytes + legacyCAFBytes
    }
    var libraryTotalBytes: Int64 { audioTotalBytes + librarySQLiteBytes }

    /// The capacity a new recording can realistically claim.
    var usableFreeBytes: Int64? { volumeImportantUsageBytes ?? volumeAvailableBytes }

    /// C7 early warning: free space under the safety reserve.
    var isLowStorage: Bool { (usableFreeBytes ?? Int64.max) < safetyReserveBytes }

    /// Remaining recording minutes from free space minus the reserve at
    /// 32 KB/s (16 kHz mono Int16). nil when the system reports no capacity.
    var estimatedRemainingRecordingMinutes: Double? {
        guard let free = usableFreeBytes else { return nil }
        let usable = max(0, free - safetyReserveBytes)
        return Double(usable) / Double(HootzStoragePolicy.recordingBytesPerSecond) / 60
    }

    var estimatedRemainingRecordingText: String {
        guard let minutes = estimatedRemainingRecordingMinutes else { return "Unavailable" }
        if isLowStorage { return "Below reserve" }
        let wholeMinutes = Int(minutes.rounded(.down))
        if wholeMinutes >= 60 {
            return "\(wholeMinutes / 60) h \(wholeMinutes % 60) min"
        }
        return "\(wholeMinutes) min"
    }

    /// The early-warning line: shown in Settings now, and exposed through
    /// `SpeechProbe.storageEarlyWarningText` for the recorder card later.
    /// A full disk is still handled fail-closed by the capture writer.
    var earlyWarningText: String? {
        guard isLowStorage else { return nil }
        return HootzStoragePolicy.earlyWarningText(reserveBytes: safetyReserveBytes)
    }

    /// Volume read failures and per-directory attribute errors — surfaced,
    /// never swallowed.
    var hasScanErrors: Bool { !errors.isEmpty }

    /// When this snapshot was taken (UI freshness note).
    var scannedAt: Date = Date()
}

/// One row of the "remove audio" preview list.
struct DeletableAudioItem: Sendable, Equatable, Identifiable {
    enum Kind: String, Sendable {
        case recording = "Recording"
        case imported = "Import"
    }
    /// The completed job's ID — removal is always keyed by job.
    let id: UUID
    let kind: Kind
    let meetingTitle: String
    let occurrenceDate: Date
    /// On-disk bytes this item would free right now.
    let byteCount: Int64
    /// False when every directory is already gone (stale listing after an
    /// interrupted cleanup): the row is listed with zero bytes so the job
    /// still gets its state stamped on removal.
    let hasOnDiskAudio: Bool
}

/// Per-item outcome of `removeCompletedTranscriptionAudio` — reported one
/// line per job, so a partial failure is visible and retryable.
struct AudioRemovalResult: Sendable, Equatable, Identifiable {
    enum Status: Sendable, Equatable {
        case removed(Int64)
        case alreadyGone
        case skipped
        case failed(String)
    }
    var id: UUID { jobID }
    let jobID: UUID
    let displayName: String
    let status: Status

    var isFailure: Bool {
        if case .failed = status { return true }
        return false
    }

    var summaryLine: String {
        switch status {
        case .removed(let bytes):
            return "Removed \(bytes.formatted(.byteCount(style: .file))) — transcript kept."
        case .alreadyGone:
            return "Audio was already gone; marked done — transcript kept."
        case .skipped:
            return "Skipped: not a verified-complete transcription; its audio was kept."
        case .failed(let message):
            return "Failed: \(message)"
        }
    }
}

/// Outcome of deleting one pending transcription job: the row is already
/// gone from the queue when this is returned, so the only remaining detail
/// is how much audio was freed and which directories (if any) could not be
/// removed — those are unreferenced and left to the orphan sweep.
struct TranscriptionJobDeletion: Sendable, Equatable {
    let jobID: UUID
    let removedAudioByteCount: Int64
    let audioRemovalFailures: [String]
}

/// Result of one orphan sweep pass (counts logged at `restore()`).
struct OrphanSweepResult: Sendable, Equatable {
    var scanned: Int
    var removed: Int
    var failures: [String]
    var liveReferenceCount: Int
}

/// Nonisolated filesystem helpers for C7: attribute-only sizes, the volume
/// capacity pair, directory removal with a byte count, and the orphan sweep.
/// Nothing here opens or reads file contents, and nothing addresses
/// `HootzSpeechProbe` except the caller's single legacy `sample.caf` size.
enum HootzStorageAccounting {

    struct DirectoryUsage: Sendable, Equatable {
        var byteCount: Int64 = 0
        var fileCount: Int = 0
        var lastModified: Date? = nil
        var errors: [String] = []
    }

    enum DirectoryRemoval: Sendable, Equatable {
        case removed(Int64)
        case absent
        case failed(String)
    }

    /// Recursive attribute pass over one directory: total logical byte size
    /// of regular files, file count, directory modification date, and every
    /// per-entry failure. A missing directory reports zeros (not an error).
    static func directoryUsage(at url: URL) -> DirectoryUsage {
        let manager = FileManager.default
        var usage = DirectoryUsage()
        guard manager.fileExists(atPath: url.path) else { return usage }
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let enumerator = manager.enumerator(
            at: url, includingPropertiesForKeys: keys,
            options: [], errorHandler: { child, error in
                usage.errors.append("\(child.lastPathComponent): \(error.localizedDescription)")
                return true
            }
        ) else {
            usage.errors.append("\(url.lastPathComponent): directory could not be listed")
            return usage
        }
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: Set(keys)) else {
                usage.errors.append("\(child.lastPathComponent): attributes unreadable")
                continue
            }
            guard values.isRegularFile == true, let size = values.fileSize else { continue }
            usage.byteCount += Int64(size)
            usage.fileCount += 1
        }
        usage.lastModified = (try? manager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        return usage
    }

    /// Attribute-only size of one file; zero when absent or unreadable
    /// (a size that cannot be confirmed must never be reported as used).
    static func fileByteSize(at url: URL) -> Int64 {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return 0 }
        return max(0, size.int64Value)
    }

    /// Both volume capacities for the volume hosting `url`. Important-usage
    /// capacity (iOS 11.3+) is the honest number for "can I keep recording"
    /// because it counts space the system will purge for this app; plain
    /// available is reported alongside it.
    static func volumeCapacities(for url: URL) -> (available: Int64?, important: Int64?) {
        guard let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        ) else { return (nil, nil) }
        return (
            values.volumeAvailableCapacity.map { Int64($0) },
            values.volumeAvailableCapacityForImportantUsage
        )
    }

    /// One scan pass for `SpeechProbe.storageAccounting`, run off the main
    /// actor. Import candidates come from the durable manifests (actor
    /// scan), each then measured from its on-disk directory.
    static func scan(
        partsRoot: URL = CapturePartStore.defaultRootDirectory,
        importsRoot: URL = AudioImportStore.defaultRootDirectory,
        importStore: AudioImportStore,
        libraryDirectory: URL
    ) async -> (
        partSources: [CapturePartSourceUsage],
        importUsages: [ImportCandidateUsage],
        libraryBytes: Int64,
        errors: [String]
    ) {
        var errors: [String] = []

        // Audio parts, per source directory + caller sums the total.
        var partSources: [CapturePartSourceUsage] = []
        let partsEntries = (try? FileManager.default.contentsOfDirectory(atPath: partsRoot.path)) ?? []
        for entry in partsEntries where CapturePartStore.isValidIdentifier(entry) {
            let url = partsRoot.appending(path: entry, directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let usage = directoryUsage(at: url)
            errors.append(contentsOf: usage.errors)
            partSources.append(CapturePartSourceUsage(
                captureSourceID: entry, byteCount: usage.byteCount,
                fileCount: usage.fileCount, lastModified: usage.lastModified
            ))
        }

        // Imports: staged + committed candidate directories, measured from
        // disk; manifest scan failures are surfaced, never dropped.
        var importUsages: [ImportCandidateUsage] = []
        let staged = await importStore.stagedCandidates()
        let committed = await importStore.adoptCommitted()
        for report in [staged, committed] {
            for candidate in report.candidates {
                let usage = directoryUsage(
                    at: importsRoot.appending(path: candidate.candidateID.uuidString, directoryHint: .isDirectory)
                )
                errors.append(contentsOf: usage.errors)
                importUsages.append(ImportCandidateUsage(
                    candidateID: candidate.candidateID.uuidString,
                    state: candidate.state,
                    byteCount: usage.byteCount,
                    fileCount: usage.fileCount
                ))
            }
            for failure in report.failures {
                errors.append("Import manifest \(failure.candidateID?.uuidString ?? "?"): \(failure.error.localizedDescription)")
            }
        }

        // Library SQLite: the whole protected directory (main DB plus any
        // journal/sidecar files), attribute-only.
        let library = directoryUsage(at: libraryDirectory)
        errors.append(contentsOf: library.errors)

        return (partSources, importUsages, library.byteCount, errors)
    }

    /// Delete one directory, measuring its bytes first for the report. A
    /// directory that vanished between measurement and removal (a racing
    /// cleanup or a legacy sweep) counts as absent, not as a failure.
    static func removeDirectory(at url: URL) -> DirectoryRemoval {
        let usage = directoryUsage(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        do {
            try FileManager.default.removeItem(at: url)
            return .removed(usage.byteCount)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return .absent
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Pure orphan sweep over `HootzCaptureParts`: only recognized part
    /// directories, never live-referenced IDs, only older than `minimumAge`,
    /// never files and never unrecognised names. Returns counts for the log.
    static func sweepOrphanPartDirectories(
        root: URL,
        liveSourceIDs: Set<String>,
        now: Date,
        minimumAge: TimeInterval
    ) -> OrphanSweepResult {
        let manager = FileManager.default
        var result = OrphanSweepResult(scanned: 0, removed: 0, failures: [], liveReferenceCount: liveSourceIDs.count)
        guard let entries = try? manager.contentsOfDirectory(atPath: root.path) else {
            return result
        }
        for entry in entries {
            guard CapturePartStore.isValidIdentifier(entry), !liveSourceIDs.contains(entry) else { continue }
            let url = root.appending(path: entry, directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            // Age bound from the directory's own modification date: writers
            // touch it on every rotate/create, so a live capture is fresh.
            guard let attributes = try? manager.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) >= minimumAge else { continue }
            result.scanned += 1
            do {
                try manager.removeItem(at: url)
                result.removed += 1
            } catch {
                result.failures.append("\(entry): \(error.localizedDescription)")
            }
        }
        return result
    }
}

#if PERSONAL_BETA
/// Bridges AVAudioRecorder delegate callbacks — which can arrive on an
/// arbitrary queue — onto the main actor. Each bridge belongs to one recorder,
/// so SpeechProbe can ignore stale callbacks by identity.
private final class RecorderEventBridge: NSObject, AVAudioRecorderDelegate, @unchecked Sendable {
    private let handle: @MainActor @Sendable (Bool) -> Void

    init(handle: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.handle = handle
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let handle = self.handle
        Task { @MainActor in handle(flag) }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        let handle = self.handle
        Task { @MainActor in handle(false) }
    }
}
#endif

// MARK: - C3 Apple analyzer input from durable capture parts

/// Pull-based adapter that turns one frozen `CapturePartReader` timeline into
/// `AnalyzerInput` buffers for a single `SpeechAnalyzer`.
///
/// - Reads at most one 1-second window of the 16 kHz mono Int16 timeline per
///   `next()` call, so memory is bounded by that window (≤ 32 KB of stored
///   PCM) plus one converted buffer — never the whole session, never a
///   temporary CAF.
/// - Reads are exact: a missing or short part throws and the input stream
///   fails; no silence is substituted, so the analyzer can never transcribe
///   fabricated audio.
/// - The stateful `AVAudioConverter` (created only when the analyzer's
///   advertised format differs from the captured format) has priming
///   disabled, so converted samples are not shifted into a later buffer and
///   each `bufferStartTime` stays accurate and non-overlapping. Time codes
///   are the global captured timeline starting at zero; the part timeline is
///   gapless by construction (pauses/interruptions are separate events, never
///   inserted zeros).
/// - `next()` is called serially by `AsyncThrowingStream(unfolding:)`; the
///   class is `@unchecked Sendable` for that one-consumer contract.
private final class CapturePartAnalyzerSource: @unchecked Sendable {
    /// 1 s at 16 kHz: small enough that analyzer results keep arriving,
    /// large enough that per-window bookkeeping stays cheap.
    static let windowFrames = Int(CapturePartStore.sampleRate)

    /// Exactly what the parts store writes: mono Int16 at 16 kHz.
    static let nativeFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: CapturePartStore.sampleRate,
        channels: 1, interleaved: true
    )!

    private let reader: CapturePartReader
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private var nextInputFrame = 0
    /// Converted frames emitted so far, in the analyzer's own sample rate.
    private var emittedFrames = 0
    private var pending: [AnalyzerInput] = []
    private var ended = false

    /// - Parameter targetFormat: the format returned by
    ///   `SpeechAnalyzer.bestAvailableAudioFormat(...)`. It is never guessed.
    /// - Parameter startFrame: global 16 kHz timeline offset of this
    ///   reader's frame 0 (C5 import scheduler feeds one part at a time and
    ///   needs global timestamps; live capture passes the default 0). The
    ///   emitted-frame counter starts at the same instant expressed in the
    ///   target format's rate, so buffer start times stay global.
    init(reader: CapturePartReader, targetFormat: AVAudioFormat, startFrame: Int = 0) throws {
        self.reader = reader
        self.targetFormat = targetFormat
        emittedFrames = Int(
            (Double(startFrame) * (targetFormat.sampleRate / Self.nativeFormat.sampleRate)).rounded()
        )
        if Self.formatsMatch(Self.nativeFormat, targetFormat) {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: Self.nativeFormat, to: targetFormat) else {
                throw ProbeError("The speech analyzer's audio format could not be prepared.")
            }
            // Priming would shift converted audio into a later buffer and
            // invalidate the original start time (`AnalyzerInput` requires
            // accurate, non-overlapping time codes).
            converter.primeMethod = .none
            self.converter = converter
        }
    }

    /// The next analyzer input, or nil after the whole timeline was emitted.
    func next() throws -> AnalyzerInput? {
        while true {
            if !pending.isEmpty { return pending.removeFirst() }
            guard !ended else { return nil }
            if nextInputFrame >= reader.totalFrames {
                ended = true
                if let converter { enqueue(try drain(converter)) }
                continue
            }
            let end = min(nextInputFrame + Self.windowFrames, reader.totalFrames)
            let frames = nextInputFrame..<end
            nextInputFrame = end
            let input = try Self.makeNativeBuffer(reader: reader, frames: frames)
            if let converter {
                enqueue(try convert(converter, input: input))
            } else {
                append(input)
            }
        }
    }

    // MARK: Conversion

    /// Converts one native window, draining every output buffer the
    /// converter produces for it (a rate change can need more than one).
    private func convert(
        _ converter: AVAudioConverter, input: AVAudioPCMBuffer
    ) throws -> [AVAudioPCMBuffer] {
        var outputs: [AVAudioPCMBuffer] = []
        let ratio = targetFormat.sampleRate / Self.nativeFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 1_024
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                throw ProbeError("Could not allocate the analyzer's audio buffer.")
            }
            var conversionError: NSError?
            var consumed = false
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
                // The output filled; the next iteration only asks for the
                // remaining converted samples (the input block reports
                // `.noDataNow` from here on).
                outputs.append(output)
            case .inputRanDry:
                outputs.append(output)
                return outputs
            case .endOfStream:
                // The stream continues with later windows, so a self-reported
                // end of stream is a failure, not a clean finish.
                throw ProbeError("Audio conversion ended early.")
            case .error:
                throw ProbeError(
                    "Analyzer audio conversion failed: \(conversionError?.localizedDescription ?? "unknown error")."
                )
            @unknown default:
                throw ProbeError("Analyzer audio conversion returned an unknown status.")
            }
        }
    }

    /// Flushes the converter's internal state at the end of the timeline so
    /// tail samples are not silently dropped. Bounded: no input is ever fed
    /// again, so the converter reports `.endOfStream` once drained; the loop
    /// guard only protects against an impossible status cycle.
    private func drain(_ converter: AVAudioConverter) throws -> [AVAudioPCMBuffer] {
        var outputs: [AVAudioPCMBuffer] = []
        for _ in 0..<64 {
            let capacity = AVAudioFrameCount(targetFormat.sampleRate)
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                throw ProbeError("Could not allocate the analyzer's audio buffer.")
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
            outputs.append(output)
            switch status {
            case .haveData:
                continue
            case .inputRanDry, .endOfStream:
                return outputs
            case .error:
                throw ProbeError(
                    "Analyzer audio conversion failed while finishing: \(conversionError?.localizedDescription ?? "unknown error")."
                )
            @unknown default:
                throw ProbeError("Analyzer audio conversion returned an unknown status.")
            }
        }
        throw ProbeError("Analyzer audio conversion did not finish.")
    }

    // MARK: Buffers

    /// Builds the native 16 kHz Int16 buffer for one exact logical frame
    /// range. The stored bytes are copied as-is (little-endian Int16 on all
    /// supported arm64 devices).
    private static func makeNativeBuffer(
        reader: CapturePartReader, frames: Range<Int>
    ) throws -> AVAudioPCMBuffer {
        let data = try reader.pcmData(in: frames)
        guard data.count == frames.count * CapturePartStore.bytesPerFrame else {
            throw ProbeError("The captured audio window was not read exactly.")
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: nativeFormat, frameCapacity: AVAudioFrameCount(frames.count)
        ), let channel = buffer.int16ChannelData?[0] else {
            throw ProbeError("Could not allocate the analyzer's input buffer.")
        }
        buffer.frameLength = AVAudioFrameCount(frames.count)
        data.withUnsafeBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                memcpy(channel, base, raw.count)
            }
        }
        return buffer
    }

    /// Appends one converted output with its global start time. Empty outputs
    /// are skipped; time advances only by frames actually emitted, so the
    /// stream is contiguous and never overlaps.
    private func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        pending.append(AnalyzerInput(
            buffer: buffer,
            bufferStartTime: CMTime(
                value: CMTimeValue(emittedFrames),
                timescale: CMTimeScale(targetFormat.sampleRate)
            )
        ))
        emittedFrames += Int(buffer.frameLength)
    }

    private func enqueue(_ buffers: [AVAudioPCMBuffer]) {
        for buffer in buffers { append(buffer) }
    }

    private static func formatsMatch(_ first: AVAudioFormat, _ second: AVAudioFormat) -> Bool {
        first.commonFormat == second.commonFormat
            && first.sampleRate == second.sampleRate
            && first.channelCount == second.channelCount
            && first.isInterleaved == second.isInterleaved
    }
}

private struct ProbeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
