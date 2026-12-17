import CoreTransferable
import CryptoKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Deterministic, domain-separated stable identities (C1 foundation).
/// UUIDv5-style: SHA-256 over a namespace label and the seed, with the
/// version and variant bits forced, so the same seed always yields the
/// same UUID across launches, devices, and stores — a derived identity is
/// as stable as an allocated one, but never needs to be persisted to be
/// reproducible.
enum StableIdentity: Sendable {
    /// Derives one UUID from `namespace` + `seed`. Different namespaces
    /// always yield distinct UUIDs for the same seed, which is what makes
    /// the typed identities (capture source vs transcription work)
    /// distinct from each other and from the session UUID they derive
    /// from.
    static func derived(namespace: String, seed: String) -> UUID {
        let digest = SHA256.hash(data: Data("\(namespace)\u{1F}\(seed)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return bytes.withUnsafeBytes { raw in
            UUID(uuid: (
                raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15]
            ))
        }
    }

    /// The stable capture-source identity for a single-source meeting
    /// whose record predates durable capture IDs. Derived from the
    /// meeting's existing stable UUID, so every read resolves the same
    /// legacy identity without rewriting committed meeting rows.
    static func legacyCaptureSourceID(forMeetingID id: UUID) -> UUID {
        derived(namespace: "hootz.captureSource.meeting", seed: id.uuidString)
    }
}

/// One anonymous speaker turn, e.g. "Speaker 2". Ordinals are assigned in
/// order of first appearance within one meeting and keep that number for the
/// whole session, so one acoustic cluster keeps one label; an ordinal never
/// encodes identity. `id` is deterministic
/// (`speaker<ordinal>:<first segment id>`) and therefore survives relaunches,
/// restores and later text corrections — it is the key a `PersonRelation.saidBy`
/// reference attaches to. A founder-confirmed name is stored separately on the
/// meeting (`MeetingRecord.speakerNames`), keyed by this ordinal, so
/// `displayLabel` itself stays anonymous. `start`/`end` are acoustic overlap
/// bounds for the attributed lines: the intersection of each line's known time
/// range with the winning diarizer span, merged across the turn. They are nil
/// when no attributed line carried usable timing; a next-line start may bound
/// attribution but is never reported as an end beyond the measured overlap.
struct SpeakerTurn: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let ordinal: Int
    let start: Double?
    let end: Double?
    /// Segment ids ("locale:lineIndex") this turn covers, in timeline order.
    let segmentIDs: [String]

    /// "Speaker 1", "Speaker 2", … — anonymous by construction.
    var displayLabel: String { "Speaker \(ordinal)" }

    static func stableID(ordinal: Int, firstSegmentID: String?) -> String {
        "speaker\(ordinal):\(firstSegmentID ?? "-")"
    }
}

/// One recognized line's diarization cluster, if any. `cluster` is only ever
/// compared for equality with other lines' clusters — whatever an on-device
/// diarizer emits (index, UUID, opaque label). It is never parsed as a person
/// and never crosses meetings. `start`/`end` are the overlap interval the line
/// and the winning span genuinely share: transcript timing bounds the acoustic
/// evidence, and neither end is extended beyond what was measured.
struct SpeakerClusterAssignment: Equatable, Sendable {
    let segmentID: String
    let cluster: String?
    let start: Double?
    let end: Double?
}

/// Turns per-line diarization clusters into stable anonymous speaker turns.
///
/// Contract: a line without a cluster stays unattributed — it never borrows
/// the previous or next speaker, so a label appears only where a diarizer
/// actually produced one. Consecutive lines sharing a cluster form one turn; a
/// cluster that reappears after another (or after unattributed lines) starts a
/// new turn with the same ordinal, because it is the same voice, not a new
/// person. No clusters means no turns, never a default "Speaker 1".
enum AnonymousSpeakerTurns {
    static func build(_ assignments: [SpeakerClusterAssignment]) -> [SpeakerTurn] {
        var ordinals: [String: Int] = [:]
        var turns: [SpeakerTurn] = []
        var current: (cluster: String, segmentIDs: [String], start: Double?, end: Double?)?

        func flush() {
            guard let turn = current, let ordinal = ordinals[turn.cluster] else { return }
            turns.append(SpeakerTurn(
                id: SpeakerTurn.stableID(ordinal: ordinal, firstSegmentID: turn.segmentIDs.first),
                ordinal: ordinal,
                start: turn.start,
                end: turn.end,
                segmentIDs: turn.segmentIDs
            ))
            current = nil
        }

        for assignment in assignments {
            let cluster = assignment.cluster?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !cluster.isEmpty else {
                flush()
                continue
            }
            if var running = current, running.cluster == cluster {
                running.segmentIDs.append(assignment.segmentID)
                if let start = assignment.start {
                    running.start = running.start.map { min($0, start) } ?? start
                }
                if let end = assignment.end {
                    running.end = running.end.map { max($0, end) } ?? end
                }
                current = running
                continue
            }
            flush()
            if ordinals[cluster] == nil {
                ordinals[cluster] = (ordinals.values.max() ?? 0) + 1
            }
            current = (cluster, [assignment.segmentID], assignment.start, assignment.end)
        }
        flush()
        return turns
    }
}

/// Durable, honest account of the one on-device diarization pass that ran
/// before a transcript committed. Optional on `MeetingRecord` so stores saved
/// by earlier builds decode unchanged: a missing key means no diarization
/// result was recorded, never "there was one speaker". `status` never claims
/// turns that were not stored, and `note` is the same user-facing explanation
/// the live recorder shows, kept so a queued completion stays explainable
/// after the app has moved on.
struct SpeakerDiarizationEvidence: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        /// At least one anonymous turn was stored.
        case turnsFound
        /// The pass finished but no recognized line could be attributed.
        case noAttributedSpeech
        /// The on-device diarization model could not be loaded.
        case modelUnavailable
        /// The recorded timeline could not be read for diarization.
        case audioUnreadable
        /// The model ran but inference failed on this device.
        case inferenceFailed
        /// The pass was stopped (foreground/capture priority) before finishing.
        case cancelled
        /// This build has no on-device diarizer.
        case unsupportedBuild
        /// No pass was attempted (legacy single-file capture, or the recorder
        /// is still live).
        case notRun
    }

    var status: Status
    /// Number of turns actually stored on the meeting. Kept here so the
    /// evidence can never disagree with `MeetingRecord.speakerTurns`.
    var turnCount: Int
    /// Short explanation for a pass that produced no turns; nil when turns
    /// exist or no explanation is needed.
    var note: String?
}

/// One diarizer span reduced to plain values: a cluster key plus its time
/// range. Deliberately opaque — the key is never parsed as a person.
struct SpeakerSpan: Equatable, Sendable {
    let key: String
    let start: Double
    let end: Double
}

/// Keeps one diarizer span inside the real audio frames it was measured on.
/// FluidAudio's `atTime` offset makes returned times global, but its final
/// chunk is zero-padded to the model's chunk size, so a returned end can run
/// past the capture's true end. Clamping is subtractive only: it never
/// extends a span, moves a cluster, or invents an end.
enum SpeakerSpanSanitizer {
    static func clamped(_ span: SpeakerSpan, start: Double, end: Double) -> SpeakerSpan? {
        guard start.isFinite, end.isFinite, end > start,
              span.start.isFinite, span.end.isFinite else { return nil }
        let lower = max(span.start, start)
        let upper = min(span.end, end)
        guard upper > lower else { return nil }
        return SpeakerSpan(key: span.key, start: lower, end: upper)
    }
}

/// One transcript line as the aligner sees it: stable id, owning pass, and the
/// time range the recognizer recorded (`end` only when the stamp carried one).
struct SpeakerLine: Equatable, Sendable {
    let id: String
    let locale: String
    let start: Double
    let end: Double?
}

/// Maps diarizer spans onto transcript lines, producing the
/// `SpeakerClusterAssignment` list `AnonymousSpeakerTurns` consumes.
///
/// Pure and engine-free, so it can be checked without any audio or model.
/// Rules, matching the proven `SpeakerAlignment` contract:
/// - a line is attributed to the span with the largest **strictly positive**
///   overlap; no overlap means no label (never a neighbour's cluster);
/// - a line's upper bound for matching is its own recorded end, else the next
///   line's start in the same pass (a line cannot outlast the next one); with
///   neither, the line stays unattributed rather than guessed;
/// - the stored start/end are the genuine overlap of that line's known range
///   and the winning span, so an inferred line end is never exposed as a
///   measured acoustic end;
/// - an unattributed line keeps its place in the list with `cluster == nil`, so
///   `AnonymousSpeakerTurns` can break a turn there instead of merging one
///   voice across a gap;
/// - a cluster must own at least `minimumClusterSeconds` of attributed speech
///   across the recording before it earns an ordinal, so a cough or a door
///   never becomes "Speaker 3".
enum SpeakerTurnAlignment {
    /// Matches the diarizer's own minimum speech segment (1 s), so a cluster
    /// that only ever produced sub-second slivers is dropped, not numbered.
    static let minimumClusterSeconds = 1.0

    static func assignments(spans: [SpeakerSpan], lines: [SpeakerLine]) -> [SpeakerClusterAssignment] {
        guard !spans.isEmpty, !lines.isEmpty else { return [] }
        var nextStart: [String: Double] = [:]
        var followingStartByLocale: [String: Double] = [:]
        for line in lines.reversed() {
            nextStart[line.id] = followingStartByLocale[line.locale]
            followingStartByLocale[line.locale] = line.start
        }

        // One row per considered line, including lines no span covered. Those
        // nil-cluster rows are boundaries, not labels: they stop a later line
        // of the same voice from merging into an earlier turn across a gap.
        struct Row {
            let assignment: SpeakerClusterAssignment
            let overlap: Double
        }
        var rows: [Row] = []
        for line in lines {
            guard let end = line.end ?? nextStart[line.id], end > line.start else {
                rows.append(Row(
                    assignment: SpeakerClusterAssignment(
                        segmentID: line.id, cluster: nil,
                        start: line.start, end: line.end
                    ),
                    overlap: 0
                ))
                continue
            }
            var best: (key: String, start: Double, end: Double, overlap: Double)?
            for span in spans where span.start < end && line.start < span.end {
                let overlapStart = max(line.start, span.start)
                let overlapEnd = min(end, span.end)
                let overlap = overlapEnd - overlapStart
                guard overlap > 0 else { continue }
                if best == nil || overlap > (best?.overlap ?? 0) {
                    best = (span.key, overlapStart, overlapEnd, overlap)
                }
            }
            guard let best else {
                rows.append(Row(
                    assignment: SpeakerClusterAssignment(
                        segmentID: line.id, cluster: nil,
                        start: line.start, end: end
                    ),
                    overlap: 0
                ))
                continue
            }
            rows.append(Row(
                assignment: SpeakerClusterAssignment(
                    segmentID: line.id, cluster: best.key,
                    start: best.start, end: best.end
                ),
                overlap: best.overlap
            ))
        }
        guard !rows.isEmpty else { return [] }
        var totals: [String: Double] = [:]
        for row in rows {
            guard let cluster = row.assignment.cluster else { continue }
            totals[cluster, default: 0] += row.overlap
        }
        let usable = Set(totals.filter { $0.value >= minimumClusterSeconds }.map(\.key))
        guard !usable.isEmpty else { return [] }
        // Chronological, so `AnonymousSpeakerTurns` numbers "Speaker 1" by
        // first appearance and one voice keeps one ordinal. Nil-cluster rows
        // are kept in that same order so they flush the running turn.
        return rows
            .map { row -> SpeakerClusterAssignment in
                guard let cluster = row.assignment.cluster, usable.contains(cluster) else {
                    return SpeakerClusterAssignment(
                        segmentID: row.assignment.segmentID, cluster: nil,
                        start: row.assignment.start, end: row.assignment.end
                    )
                }
                return row.assignment
            }
            .sorted { lhs, rhs in
                let lhsStart = lhs.start ?? 0
                let rhsStart = rhs.start ?? 0
                if lhsStart != rhsStart { return lhsStart < rhsStart }
                return lhs.segmentID < rhs.segmentID
            }
    }
}

struct MeetingTranscriptPass: Codable, Equatable, Identifiable, Sendable {
    let locale: String
    let seconds: Double
    let text: String

    var id: String { locale }
}

/// Capture events record what the app observed without inserting silence
/// or changing transcript timestamps.
struct CaptureGapEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case privacyPause
        case privacyResume
        case interruption
        case interruptionResume
        case routeChange
        case timedStop
        case failure
        case recoveredWithoutFinish
    }

    var kind: Kind
    var at: Date
    /// Reliable wall-clock duration of the preceding privacy/interruption
    /// pause (monotonic measurement), stamped on the matching resume event.
    var seconds: Double? = nil
    /// Offset on the captured-frame timeline (seconds of audio captured so
    /// far) at which the event occurred. Captured time excludes pauses; this
    /// lets `MeetingRecord.occurrenceDate(forCapturedSeconds:)` map a
    /// transcript timestamp back to wall-clock occurrence time without
    /// inserting silence or shifting transcript stamps. Optional so stores
    /// written before this field decode unchanged (legacy events have no
    /// offset and keep the original createdAt + start rule).
    var capturedSeconds: Double? = nil
}

/// One locally proposed action item, cited back to the transcript line it
/// came from (Build 11). Labeled a suggestion in the UI until confirmed:
/// `confirmed` items survive regeneration, while unconfirmed ones are
/// replaced by a fresh proposal pass. The stable `id` is what makes a
/// confirmed item recognizable across regenerations. `sourceID` is the
/// segment id ("locale:lineIndex") and `sourceText` is that line verbatim
/// at generation time; a later correction that changes the line makes the
/// citation stale (flagged for display, never silently dropped once
/// confirmed). `owner`/`due` are kept only when the cited line explicitly
/// stated them.
struct ProposedActionItem: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var text: String
    var evidence: String
    var sourceID: String
    var sourceText: String
    var owner: String? = nil
    var due: String? = nil
    /// The person the work is owed to, when the cited line says so ("send it
    /// to Priya"). Optional for the same backward compatibility as `owner`/
    /// `due`: older stores decode unchanged and nil re-encodes with no key.
    var owedTo: String? = nil
    var confirmed: Bool = false
    /// Mine / Others / Needs review (M3). Optional so stores saved by earlier
    /// builds decode unchanged and re-encode without the key; nil reads as
    /// "not triaged", which the UI shows as Needs review rather than guessing.
    var assignment: ActionItemAssignment? = nil
    /// Set when a later extraction proposes the same subject with a different
    /// deadline, or says the work is cancelled. The confirmed item keeps its
    /// identity; nothing is silently duplicated or overwritten.
    var review: ActionItemReview? = nil
    /// Reversible "done" state for a confirmed item. Optional for the same
    /// backward compatibility: nil/false both mean open.
    var completed: Bool? = nil
}

extension ProposedActionItem {
    /// The triage label, defaulting an untriaged item to Needs review so the
    /// UI never implies ownership it does not have.
    var displayAssignment: ActionItemAssignment { assignment ?? .needsReview }

    var isCompleted: Bool { completed == true }
}

/// Who an item belongs to (M3). Derived only from evidence the transcript or
/// the meeting already carries: a grounded owner name, the founder's enrolled
/// "me" markers, or the cited line's stored speaker attribution. The rules
/// live in `ActionItemTriage` (MeetingSummary.swift); the type lives here so
/// this file stays self-contained for the standalone history check.
enum ActionItemAssignment: String, Codable, Equatable, Sendable {
    /// The founder's own commitment (grounded owner is "me", the cited turn is
    /// the line the founder marked as themselves, or a first-person promise on
    /// an unattributed line).
    case mine
    /// A named other person's commitment, with that name grounded in the line.
    case others
    /// Someone is on the hook but the evidence does not say who — an
    /// unassigned pronoun, a request addressed to nobody in particular, or a
    /// second/third-person line with no name.
    case needsReview
}

/// Why a confirmed item needs a second look after a later extraction pass.
enum ActionItemReviewFlag: String, Codable, Equatable, Sendable {
    /// The same subject was proposed again with a different deadline.
    case dueChanged
    /// The same subject was proposed again with explicit cancellation wording.
    case cancelled
}

/// One review flag attached to a confirmed item. The previous and proposed
/// deadlines are both copied verbatim from their own cited lines; the app never
/// merges or reformats them into a single "new" deadline.
struct ActionItemReview: Codable, Equatable, Sendable {
    var flag: ActionItemReviewFlag
    var previousDue: String? = nil
    var proposedDue: String? = nil
    var evidence: String
    var at: Date
}

/// One accepted manual transcript correction, kept only so the founder can
/// take it back (Gate 2, U4 "undo"). `previousText` is the line's text
/// exactly as stored before the edit (the time stamp belongs to the pass line,
/// not to this value); `correctedText` is what the edit wrote. Storing both
/// lets undo verify the line has not changed again instead of overwriting
/// newer work. The stored history is bounded to
/// `MeetingRecord.correctionUndoLimit` entries with the most recent last — one
/// level today, in the shape a deeper stack would use.
struct TranscriptCorrection: Codable, Equatable, Sendable {
    var segmentID: String
    var previousText: String
    var correctedText: String
    var at: Date
    /// Whether the line carried an unclear mark when the correction replaced
    /// its text. The correction clears that mark; undo puts it back, so undo
    /// reverses this slice's own effects without touching speaker labels.
    var wasUnclear: Bool = false
}

/// Why a transcript line is marked unclear. Only `manual` exists: the founder
/// decided the recorded words are not usable. A recognizer-confidence source,
/// if one is ever wired in, would add a case here rather than change the
/// stored shape.
enum UnclearOrigin: String, Codable, Sendable {
    case manual
}

/// One transcript line the founder explicitly marked unclear. Never derived
/// from the line's wording: a flag exists only because someone marked it, and
/// it never rewrites the stored text.
struct UnclearSegmentFlag: Codable, Equatable, Sendable {
    /// The line's stable citation id ("locale:lineIndex").
    var segmentID: String
    var markedAt: Date
    var origin: UnclearOrigin = .manual
}

/// How a person relates to a recorded conversation (Gate 4 building block).
/// Three different kinds of evidence, never merged: `mentioned` — the name
/// was spoken but the person may not be present; `present` — observed without
/// owning a speaking turn; `saidBy` — owns anonymous speaker turns the founder
/// named. Code must never turn `mentioned` into `saidBy` from text alone.
/// Lives here (not MemoryModels) so MeetingHistoryView stays self-contained
/// for the standalone `check-history` compile.
enum PersonRelation: String, Codable, Hashable, Sendable {
    case mentioned
    case present
    case saidBy
}

/// One reviewable person suggestion for a meeting. Produced only by an
/// explicit "Find people" action; every reference cites the transcript
/// evidence (segment ids) it came from. Derivation rules live in
/// `PersonReferenceDerivation` (MemoryModels.swift).
struct PersonReference: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var displayName: String
    var relation: PersonRelation
    var speakerTurnIDs: [String]? = nil
    var evidenceSegmentIDs: [String]
    var sessionIDs: [UUID]
}

// MARK: - Persisted event suggestion (M7)

/// One stored calendar-event suggestion on a meeting (Gate 3, M7). Lives here
/// beside `ProposedActionItem` because it persists on `MeetingRecord`, so this
/// file stays self-contained for the standalone history checks. The spotter and
/// planner rules live in `CalendarEventSuggestion.swift`.
///
/// Additive and decode-tolerant: every field has a default, and the meeting
/// stores an optional array, so a library written before this type existed
/// decodes unchanged and nil re-encodes with no key. Suggestions only: no
/// calendar write happens, and `confirmed` is a local decision.
struct CalendarEventSuggestion: Codable, Identifiable, Equatable, Sendable {
    /// Stable: `event:<segmentID>:<sentenceIndex>`, so a correction that leaves
    /// the line intact keeps the same identity and the founder's choice.
    var id: String = ""
    /// The stored sentence, verbatim.
    var title: String = ""
    /// The exact date span, verbatim from `title`.
    var dateText: String = ""
    /// Resolved date; the day is grounded, the time only when `hasTime`.
    var startDate: Date? = nil
    /// False ⇒ all-day, time unset. Never filled in later.
    var hasTime: Bool = false
    var sourceID: String = ""
    var sourceText: String = ""
    /// The founder confirmed this suggestion locally. No calendar write has
    /// happened and none is implied: confirmation only preserves the suggestion
    /// across regeneration.
    var confirmed: Bool = false
    /// The founder rejected this suggestion. Kept (not deleted) so a re-scan
    /// cannot bring it back; the UI hides dismissed rows.
    var dismissed: Bool = false
}

extension MeetingRecord {
    /// Whether a stored event suggestion's cited line still carries the text it
    /// was read from. Confirmed suggestions are never deleted by a correction;
    /// this is what lets the UI say "verify" instead of pretending the citation
    /// still holds.
    func isStaleEventSuggestion(_ suggestion: CalendarEventSuggestion) -> Bool {
        guard let segment = segments.first(where: { $0.id == suggestion.sourceID }) else {
            return true
        }
        return segment.text != suggestion.sourceText
    }

    /// Suggestions the meeting detail shows. Storage order is timeline order;
    /// dismissed rows are hidden, never deleted.
    var visibleEventSuggestions: [CalendarEventSuggestion] {
        (calendarEventSuggestions ?? []).filter { !$0.dismissed }
    }
}

struct MeetingRecord: Codable, Identifiable, Sendable {
    let id: UUID
    var title: String
    let createdAt: Date
    var passes: [MeetingTranscriptPass]
    /// Short meeting summary generated on-device (Build 6+). Optional and
    /// defaulted so stores saved by earlier builds decode unchanged: a
    /// missing key becomes nil, and nil encodes back to no key.
    var summary: String? = nil
    /// Cited transcript lines backing `summary` (Build 37.1). One entry per
    /// summary bullet in occurrence order, so a reader can tap a bullet back
    /// to exactly that line. Optional for the same backward compatibility as
    /// `summary`: older stores decode to nil, and nil (or empty) re-encodes
    /// with no key.
    var summaryCitations: [Int]? = nil
    /// Cited, per-meeting action-item suggestions (Build 11). Optional the
    /// same way as `summary`: older stores decode to nil and re-encode with
    /// no key.
    var actionItems: [ProposedActionItem]? = nil
    /// Extractive "Key points" for this meeting (Build 25). Each bullet is a
    /// verbatim transcript sentence chosen by MMR over the lexical embedder, so
    /// "faithful" is a construction property rather than a claim to verify: the
    /// text is never rephrased, and every bullet keeps the segment ids, stamp,
    /// and speaker it came from. Optional for the same backward compatibility
    /// as `summary` — a store written before this field decodes to nil (never
    /// computed) and nil re-encodes with no key. An empty array is meaningful
    /// and distinct: the pass ran and no line qualified.
    var keyPoints: [ExtractiveBullet]? = nil
    /// Deterministic calendar-event suggestions for this meeting (Gate 3, M7).
    /// Optional so stores saved before this field decode unchanged and nil
    /// re-encodes with no key. Suggestions only: `confirmed` is a local
    /// decision and no calendar write is implied or performed. See
    /// `CalendarEventSuggestion` and `CalendarEventSpotter`.
    var calendarEventSuggestions: [CalendarEventSuggestion]? = nil
    /// Confirmed meeting-to-meeting links stored on this meeting (Build 13).
    /// Optional for backward compatibility: older stores decode to nil and
    /// re-encode with no key. Links that involve a note stay in
    /// `NoteRecord.links`, so this field only ever holds meeting IDs.
    var linkedMeetingIDs: [UUID]? = nil
    /// Library pin (Build 14). Optional so older stores decode to nil and
    /// nil re-encodes with no key; `true` means pinned, nil/false unpinned.
    var isPinned: Bool? = nil
    /// User-assigned Library folder name (Build 14). Optional the same way as
    /// `isPinned`; nil means unfiled. Stored already trimmed, whitespace-
    /// collapsed, and capped by `SpeechProbe.setMeetingFolder`.
    var folderName: String? = nil
    /// Durable identity of the audio capture this transcript came from
    /// (C1). Copied from the pending recording's `captureSourceID` when
    /// the transcript commits, so the capture session stays addressable
    /// after completion for C2–C5. Optional so stores saved by earlier
    /// builds decode unchanged; historical single-source meetings resolve
    /// a stable legacy identity instead (see `resolvedCaptureSourceID`),
    /// and are deliberately never rewritten just to persist it.
    var captureSourceID: UUID? = nil
    var captureGaps: [CaptureGapEvent]? = nil
    /// Anonymous speaker turns from an on-device diarizer (U3 groundwork).
    /// Optional so stores saved before this build decode unchanged and
    /// re-encode with no key. Nil means "no turn evidence exists", never
    /// "there was one speaker". Populated only from clusters a diarizer
    /// actually produced; see `AnonymousSpeakerTurns`.
    var speakerTurns: [SpeakerTurn]? = nil
    /// Durable outcome of the one on-device diarization pass that ran before
    /// this transcript committed. Optional so older stores decode unchanged;
    /// nil means no diarization result was recorded (an older build, a legacy
    /// single-file capture, or a live recording that has not committed yet).
    /// When present, `turnCount` always matches `speakerTurns`, and a failed
    /// or empty pass carries the same honest note the recorder would show
    /// instead of leaving the absence unexplained.
    var speakerDiarization: SpeakerDiarizationEvidence? = nil
    /// Founder-confirmed display names keyed by the anonymous speaker
    /// **ordinal** (never by turn id), so the label is stable across text
    /// corrections, which never change turns. Purely a label attach: the
    /// transcript text is never rewritten, and clearing every name removes
    /// the key again. Optional so older stores decode unchanged; nil means
    /// no speaker is named.
    var speakerNames: [Int: String]? = nil
    /// The speaker ordinal the founder marked as themselves ("This is me"),
    /// or nil. Never inferred from text or audio. Optional for the same
    /// backward compatibility as `speakerNames`.
    var selfSpeakerOrdinal: Int? = nil
    /// Reviewable person suggestions, produced only by the explicit "Find
    /// people" action. Optional so older stores decode unchanged; nil means
    /// extraction never ran (or found nothing). See `PersonReference` and
    /// `PersonReferenceDerivation`.
    var personReferences: [PersonReference]? = nil
    /// Bounded undo of the most recent accepted text correction (Gate 2, U4).
    /// Optional so older stores decode unchanged; nil means nothing is
    /// pending. Undo touches transcript text only — never speaker turns,
    /// speaker names, or "This is me".
    var correctionHistory: [TranscriptCorrection]? = nil
    /// Transcript lines the founder explicitly marked unclear (Gate 2, U4).
    /// Optional for the same backward compatibility as `speakerNames`; nil
    /// means no line was marked. Manual only: never inferred from the wording
    /// of the line.
    var unclearFlags: [UnclearSegmentFlag]? = nil
    /// Monotonic revision of this meeting's transcript text, bumped by every
    /// accepted correction and undo. Read-time consumers that cache derived
    /// text (Daily Recap's in-memory day summary) compare it to notice that
    /// the lines they were built from changed. Optional: nil reads as 0.
    var transcriptRevision: Int? = nil
}

extension MeetingRecord {
    /// Most recent accepted correction, if one is still undoable.
    var undoableCorrection: TranscriptCorrection? {
        correctionHistory?.last
    }

    /// How many corrections the store keeps for undo. One level today; the
    /// list shape is what a finer-grained undo would extend.
    static let correctionUndoLimit = 1

    /// Whether this segment id currently carries an unclear mark.
    func isSegmentUnclear(_ segmentID: String) -> Bool {
        unclearFlags?.contains { $0.segmentID == segmentID } == true
    }

    /// Appends an accepted correction and keeps only the bounded tail, then
    /// bumps the transcript revision. Never touches speaker evidence.
    mutating func recordCorrection(_ correction: TranscriptCorrection) {
        var history = correctionHistory ?? []
        history.append(correction)
        if history.count > Self.correctionUndoLimit {
            history.removeFirst(history.count - Self.correctionUndoLimit)
        }
        correctionHistory = history
        transcriptRevision = (transcriptRevision ?? 0) + 1
    }

    /// Marks or clears one line's unclear flag. Clearing the last flag writes
    /// nil, so a store with no marks stays byte-identical to one written
    /// before this field existed.
    mutating func setSegmentUnclear(_ segmentID: String, isUnclear: Bool, at: Date = Date()) {
        var flags = unclearFlags ?? []
        flags.removeAll { $0.segmentID == segmentID }
        if isUnclear {
            flags.append(UnclearSegmentFlag(segmentID: segmentID, markedAt: at))
        }
        unclearFlags = flags.isEmpty ? nil : flags
    }
}

extension MeetingRecord {
    /// The capture-source identity for this meeting: the stored durable ID
    /// when the commit carried one, otherwise the stable legacy identity
    /// derived from this meeting's own UUID (historical single-source
    /// meetings). Always non-nil and always the same value for the same
    /// meeting, so callers can treat it as the capture session's address.
    var resolvedCaptureSourceID: UUID {
        captureSourceID ?? StableIdentity.legacyCaptureSourceID(forMeetingID: id)
    }

    /// Maps a captured-timeline position (transcript seconds relative to the
    /// first captured frame, excluding pauses) to its wall-clock occurrence
    /// date. The capture starts at `createdAt`; every privacy/interruption
    /// pause whose resume event carries both a captured offset and a reliable
    /// monotonic duration adds that duration to positions at or after the
    /// pause offset. Pausing therefore never invents silence in the timeline
    /// and never shifts transcript timestamps: this single method is the
    /// conversion used by DayRecap (and available to SearchDate and any
    /// other wall-clock consumer). Legacy events without `capturedSeconds`
    /// are ignored so old recordings keep `createdAt + seconds`.
    func occurrenceDate(forCapturedSeconds seconds: Double) -> Date {
        let position = seconds.isFinite ? max(0, seconds) : 0
        var pausedBefore: Double = 0
        for event in captureGaps ?? [] {
            guard event.kind == .privacyResume || event.kind == .interruptionResume,
                  let duration = event.seconds,
                  duration.isFinite, duration > 0,
                  let offset = event.capturedSeconds,
                  offset.isFinite, offset >= 0,
                  offset <= position + 0.000_1 else { continue }
            pausedBefore += duration
        }
        return createdAt.addingTimeInterval(position + pausedBefore)
    }
}

// This file stays self-contained: the pilot check compiles it alone with
// check-history.swift, so it works over raw record lines instead of the
// TranscriptSegment helpers in MemoryModels.swift. The timeline merge below
// mirrors `TranscriptSegment.timelineOrder`.
extension MeetingRecord {
    /// The stored summary trimmed for display; nil when blank or absent.
    var displaySummary: String? {
        guard let value = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// Whether this meeting is pinned for display; nil/false both mean no.
    var isPinnedForDisplay: Bool { isPinned == true }

    /// The stored folder name trimmed for display; nil when blank or absent.
    var displayFolderName: String? {
        guard let value = folderName?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// Founder-confirmed name for one anonymous speaker ordinal, trimmed;
    /// nil when this ordinal was never named. Naming is a label attach and
    /// never touches the stored transcript text.
    func speakerName(ordinal: Int) -> String? {
        guard let raw = speakerNames?[ordinal] else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Whether the founder marked this ordinal as themselves.
    func isSelfSpeaker(ordinal: Int) -> Bool {
        selfSpeakerOrdinal == ordinal
    }

    /// Display label for one speaker ordinal: the confirmed name, else
    /// "Me" when the ordinal is the founder, else the anonymous "Speaker N".
    func speakerLabel(ordinal: Int) -> String {
        let name = speakerName(ordinal: ordinal)
        if isSelfSpeaker(ordinal: ordinal) {
            return name.map { "\($0) (me)" } ?? "Me"
        }
        return name ?? "Speaker \(ordinal)"
    }

    /// Whether any pass recognized speech worth summarizing.
    var hasTranscriptText: Bool {
        passes.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// All transcript lines from every pass, merged into one timeline: by
    /// stamp start when present (unstamped lines first), then pass and line
    /// order. Unique pass+line pairs make the order total and deterministic.
    var orderedTranscriptLines: [(start: Double?, lane: Int, line: Int, text: String)] {
        var result: [(start: Double?, lane: Int, line: Int, text: String)] = []
        for (lane, pass) in passes.enumerated() {
            for (line, raw) in pass.text.components(separatedBy: "\n").enumerated() {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                var text = trimmed
                var start: Double?
                if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                    start = Self.stampStart(String(text[text.index(after: text.startIndex)..<close]))
                    text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                }
                guard !text.isEmpty else { continue }
                result.append((start, lane, line, text))
            }
        }
        return result.sorted { Self.timelineOrder($0, $1) }
    }

    /// Extractive fallback for the summary section: the first, a middle, and
    /// the last line of the merged timeline, verbatim. Deterministic, and
    /// nothing is inferred or invented. When every picked line comes from
    /// one pass of a multi-pass meeting, the middle pick becomes the nearest
    /// line from another pass so both recognition languages stay visible.
    var excerptLines: [String] {
        let timeline = orderedTranscriptLines
        guard !timeline.isEmpty else { return [] }
        let picks = Self.evenlySpacedLineIndices(count: timeline.count, limit: Self.excerptLineLimit)
        var chosen = picks.map { timeline[$0] }
        if picks.count == 3,
           Set(timeline.map { $0.lane }).count > 1,
           Set(chosen.map { $0.lane }).count == 1 {
            let middle = picks[1]
            let homeLane = chosen[0].lane
            let otherLanes = timeline.indices.filter { timeline[$0].lane != homeLane }
            if let replacement = otherLanes.min(by: { abs($0 - middle) < abs($1 - middle) }) {
                chosen[1] = timeline[replacement]
            }
        }
        return chosen.map { $0.text }
    }

    /// One-line preview for history rows: the stored summary, or the first
    /// timeline line when no summary exists.
    var listPreview: String? {
        displaySummary ?? orderedTranscriptLines.first?.text
    }

    /// How many lines the summary-section excerpt shows.
    static let excerptLineLimit = 3

    /// Line indices spread evenly across `count` lines, always including the
    /// first and last; reused by the summarizer's bounded sampling.
    static func evenlySpacedLineIndices(count: Int, limit: Int) -> [Int] {
        guard count > 0, limit > 0 else { return [] }
        guard count > limit else { return Array(0..<count) }
        if limit == 1 { return [0] }
        var chosen: Set<Int> = [0, count - 1]
        if limit >= 3 {
            for slot in 1...(limit - 2) {
                chosen.insert(Int((Double(slot) * Double(count - 1) / Double(limit - 1)).rounded()))
            }
        }
        return chosen.sorted()
    }

    private static func timelineOrder(
        _ a: (start: Double?, lane: Int, line: Int, text: String),
        _ b: (start: Double?, lane: Int, line: Int, text: String)
    ) -> Bool {
        switch (a.start, b.start) {
        case (nil, nil): break
        case (nil, _): return true
        case (_, nil): return false
        case (let left?, let right?) where left != right: return left < right
        default: break
        }
        if a.lane != b.lane { return a.lane < b.lane }
        return a.line < b.line
    }

    /// Start seconds of one stamp's bracket content ("7.2s" → 7.2,
    /// "7.2-15.9s" → 7.2); nil when unparseable.
    private static func stampStart(_ stamp: String) -> Double? {
        var value = stamp.trimmingCharacters(in: .whitespaces)
        if value.hasSuffix("s") || value.hasSuffix("S") { value.removeLast() }
        if let dash = value.firstIndex(of: "-"), dash != value.startIndex, dash != value.index(before: value.endIndex) {
            value = String(value[..<dash])
        }
        return Double(value)
    }

    /// One rendered line of a recognition pass: its verbatim stamp, the
    /// anonymous speaker label attributed to exactly this line (never one
    /// borrowed from a neighbour), and its text. Self-contained like
    /// `orderedTranscriptLines`, so the pilot check compiles this file alone;
    /// `id` mirrors `TranscriptSegment.stableID`.
    ///
    /// `locale`, `start`, `end`, `lane` and `line` exist so the merged
    /// cross-pass timeline can be ordered and grouped the same way
    /// `MeetingRecord.timelineRows` does in the app.
    struct TranscriptRow: Identifiable, Equatable {
        let id: String
        let stamp: String?
        let speaker: String?
        let text: String
        /// Owning pass locale.
        let locale: String
        /// Parsed start of the stamp; nil for a line with no usable stamp.
        let start: Double?
        /// Parsed end of the stamp; nil when the stamp carried none.
        let end: Double?
        /// Owning pass ordinal and stored line ordinal: the deterministic tie
        /// breakers of the merged order.
        let lane: Int
        let line: Int
    }

    /// One row of the merged, cross-pass timeline. Mirrors
    /// `TranscriptTimelineRow` in MemoryModels.swift; the grouping is repeated
    /// here because this file compiles standalone in the pilot check.
    struct MergedTranscriptRow: Identifiable, Equatable {
        let row: TranscriptRow
        let groupIndex: Int
        let startsGroup: Bool
        let groupLocales: [String]
        let isBilingual: Bool

        var id: String { row.id }
        var isOverlapping: Bool { groupLocales.count > 1 }
    }

    /// Whether any line in this meeting carries speaker evidence.
    var hasSpeakerTurns: Bool {
        !(speakerTurns ?? []).isEmpty
    }

    /// The durable explanation for a diarization pass that stored no turns,
    /// if one was recorded. A successful pass with turns never produces a
    /// note; nil keeps older stores and successful runs silent.
    var speakerDiarizationNote: String? {
        guard let evidence = speakerDiarization,
              evidence.turnCount == 0,
              (speakerTurns ?? []).isEmpty else { return nil }
        let note = evidence.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return note.isEmpty ? nil : note
    }

    /// Rows for one pass, in stored line order, each carrying the label of the
    /// turn whose `segmentIDs` contains that line. A named turn shows the
    /// founder-confirmed name (or "Me"), otherwise the anonymous "Speaker N";
    /// a line outside every turn keeps `speaker == nil`: unattributed, not
    /// reassigned.
    func transcriptRows(passIndex: Int) -> [TranscriptRow] {
        guard passes.indices.contains(passIndex) else { return [] }
        let pass = passes[passIndex]
        var labels: [String: String] = [:]
        for turn in speakerTurns ?? [] {
            for segmentID in turn.segmentIDs where labels[segmentID] == nil {
                labels[segmentID] = speakerLabel(ordinal: turn.ordinal)
            }
        }
        return pass.text.components(separatedBy: "\n").enumerated().compactMap { index, raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var text = trimmed
            var stamp: String?
            var timing: (start: Double, end: Double?)?
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                let candidate = String(text[text.index(after: text.startIndex)..<close])
                if let parsed = Self.stampTiming(candidate) {
                    stamp = candidate
                    timing = parsed
                    text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            guard !text.isEmpty else { return nil }
            let id = "\(pass.locale):\(index)"
            return TranscriptRow(
                id: id,
                stamp: stamp,
                speaker: labels[id],
                text: text,
                locale: pass.locale,
                start: timing?.start,
                end: timing?.end,
                lane: passIndex,
                line: index
            )
        }
    }

    /// Every pass's rows in one timeline: by parsed start (untimed lines
    /// first, in pass order), then pass, then line. Every row appears exactly
    /// once. Consecutive rows whose recorded windows overlap share a group, so
    /// competing passes can be shown together instead of as separate language
    /// blocks; a row duplicated verbatim in another pass of the same group is
    /// marked bilingual. Nothing is merged, re-ranked, or hidden.
    var mergedTranscriptRows: [MergedTranscriptRow] {
        var rows: [TranscriptRow] = []
        for index in passes.indices {
            rows.append(contentsOf: transcriptRows(passIndex: index))
        }
        guard !rows.isEmpty else { return [] }
        rows.sort { Self.timelineOrder($0, $1) }

        func timeWindow(_ row: TranscriptRow) -> (start: Double, end: Double)? {
            guard let start = row.start else { return nil }
            return (start, max(row.end ?? start, start))
        }

        var groups: [[Int]] = []
        var groupEnds: [Double] = []
        for (position, row) in rows.enumerated() {
            if let window = timeWindow(row), let lastEnd = groupEnds.last, window.start <= lastEnd {
                groups[groups.count - 1].append(position)
                groupEnds[groupEnds.count - 1] = max(lastEnd, window.end)
            } else {
                groups.append([position])
                groupEnds.append(timeWindow(row)?.end ?? -Double.infinity)
            }
        }

        var groupOfPosition = [Int](repeating: 0, count: rows.count)
        var locales: [[String]] = groups.map { _ in [] }
        var localesByKey: [[String: Set<String>]] = groups.map { _ in [:] }
        for (groupIndex, members) in groups.enumerated() {
            for position in members {
                groupOfPosition[position] = groupIndex
                let row = rows[position]
                if !locales[groupIndex].contains(row.locale) {
                    locales[groupIndex].append(row.locale)
                }
                let key = Self.rowDuplicateKey(row.text)
                guard !key.isEmpty else { continue }
                localesByKey[groupIndex][key, default: []].insert(row.locale)
            }
        }

        return rows.enumerated().map { position, row in
            let groupIndex = groupOfPosition[position]
            let key = Self.rowDuplicateKey(row.text)
            return MergedTranscriptRow(
                row: row,
                groupIndex: groupIndex,
                startsGroup: groups[groupIndex].first == position,
                groupLocales: locales[groupIndex],
                isBilingual: (localesByKey[groupIndex][key]?.count ?? 0) > 1
            )
        }
    }

    /// Duplicate-detection key only: case-folded, whitespace-collapsed text
    /// with edge punctuation removed. Never used to rewrite or select text.
    private static func rowDuplicateKey(_ text: String) -> String {
        let folded = text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return folded.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
    }

    /// Mirrors `TranscriptSegment.timelineOrder`.
    private static func timelineOrder(_ a: TranscriptRow, _ b: TranscriptRow) -> Bool {
        switch (a.start, b.start) {
        case (nil, nil): break
        case (nil, _): return true
        case (_, nil): return false
        case (let left?, let right?) where left != right: return left < right
        default: break
        }
        if a.lane != b.lane { return a.lane < b.lane }
        return a.line < b.line
    }

    /// Parsed start and optional end of one stamp's bracket content
    /// ("7.2s" → (7.2, nil), "7.2-15.9s" → (7.2, 15.9)); nil when unparseable.
    /// Mirrors `TranscriptTiming.parse`.
    private static func stampTiming(_ stamp: String) -> (start: Double, end: Double?)? {
        var value = stamp.trimmingCharacters(in: .whitespaces)
        if value.hasSuffix("s") || value.hasSuffix("S") { value.removeLast() }
        guard !value.isEmpty else { return nil }
        if value.filter({ $0 == "-" }).count == 1, let dash = value.firstIndex(of: "-") {
            let startText = String(value[..<dash])
            let endText = String(value[value.index(after: dash)...])
            guard let start = Double(startText), let end = Double(endText),
                  start >= 0, end >= 0, end > start else { return nil }
            return (start, end)
        }
        guard !value.contains("-"), let start = Double(value), start >= 0 else { return nil }
        return (start, nil)
    }
}

struct MeetingHistoryView: View {
    let meetings: [MeetingRecord]
    let onRename: (UUID, String) -> Void
    let onDelete: (UUID) -> Void

    @State private var searchText = ""

    private struct Route: Hashable {
        let id: UUID
    }

    struct SearchResult: Identifiable {
        let meeting: MeetingRecord
        var preview: String? = nil

        var id: UUID { meeting.id }
    }

    static func results(in meetings: [MeetingRecord], matching searchText: String) -> [SearchResult] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return meetings.sorted { $0.createdAt > $1.createdAt }.compactMap { meeting in
            guard !query.isEmpty else { return SearchResult(meeting: meeting) }

            for pass in meeting.passes {
                if let match = pass.text.range(of: query, options: .caseInsensitive) {
                    return SearchResult(
                        meeting: meeting,
                        preview: "\(pass.locale): \(excerpt(from: pass.text, around: match))"
                    )
                }
            }

            guard meeting.title.range(of: query, options: .caseInsensitive) != nil else { return nil }
            return SearchResult(meeting: meeting)
        }
    }

    var body: some View {
        let results = Self.results(in: meetings, matching: searchText)
        List(results) { result in
            NavigationLink(value: Route(id: result.id)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(result.meeting.title)
                        .font(.headline)
                    Text(result.meeting.createdAt, format: .dateTime.year().month().day().hour().minute())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let preview = result.preview {
                        Text(preview)
                            .font(.subheadline)
                    } else if let fallback = result.meeting.listPreview {
                        Text(fallback)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .overlay {
            if meetings.isEmpty {
                ContentUnavailableView("No Meetings", systemImage: "clock")
            } else if results.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .navigationTitle("Meeting History")
        .searchable(text: $searchText, prompt: "Search titles and transcripts")
        .navigationDestination(for: Route.self) { route in
            if let meeting = meetings.first(where: { $0.id == route.id }) {
                MeetingHistoryDetail(meeting: meeting, onRename: onRename, onDelete: onDelete)
            } else {
                ContentUnavailableView("Meeting Unavailable", systemImage: "doc")
            }
        }
    }

    private static func excerpt(from text: String, around match: Range<String.Index>) -> String {
        let start = text.index(match.lowerBound, offsetBy: -35, limitedBy: text.startIndex) ?? text.startIndex
        let contextEnd = text.index(match.upperBound, offsetBy: 65, limitedBy: text.endIndex) ?? text.endIndex
        let end = text.index(start, offsetBy: 140, limitedBy: contextEnd) ?? contextEnd
        let snippet = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let prefix = start == text.startIndex ? "" : "…"
        let suffix = end == text.endIndex ? "" : "…"
        return prefix + snippet + suffix
    }
}

/// Summary-or-excerpt card shown in the header of every meeting detail. A
/// generated summary is always labeled as generated; until one exists the
/// card shows a clearly labeled verbatim excerpt, so every stored meeting —
/// including legacy and model-less ones — still gets a useful section.
struct MeetingSummaryContent: View {
    let meeting: MeetingRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let summary = meeting.displaySummary {
                Label("On-device summary", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                Text(summary)
                    .textSelection(.enabled)
                Text("Generated on-device; verify against the transcript below.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if meeting.excerptLines.isEmpty {
                Label("Excerpt", systemImage: "text.quote")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("No transcript text was saved, so there is nothing to summarize.")
                    .foregroundStyle(.secondary)
            } else {
                Label("Excerpt (verbatim)", systemImage: "text.quote")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(Array(meeting.excerptLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.subheadline)
                        .lineLimit(2)
                }
                .textSelection(.enabled)
                Text("Verbatim transcript lines, not a generated summary.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct MeetingHistoryDetail: View {
    let meeting: MeetingRecord
    let onRename: (UUID, String) -> Void
    let onDelete: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftTitle = ""
    @State private var renaming = false
    @State private var confirmingDelete = false

    private var trimmedTitle: String {
        draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        List {
            Section {
                Text(meeting.createdAt, format: .dateTime.year().month().day().hour().minute())
            }
            Section {
                MeetingSummaryContent(meeting: meeting)
            } header: {
                Text("Summary")
            } footer: {
                Text("Generated on-device after a transcript commits; until then, verbatim excerpt lines.")
            }
            let merged = meeting.mergedTranscriptRows
            if meeting.passes.isEmpty {
                Text("No transcripts available.")
                    .foregroundStyle(.secondary)
            } else if merged.isEmpty {
                Text("No final speech recognized.")
                    .foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(Array(merged.enumerated()), id: \.element.id) { position, item in
                        VStack(alignment: .leading, spacing: 2) {
                            if item.startsGroup, item.isOverlapping {
                                Label(
                                    "\(item.groupLocales.joined(separator: " + ")) · same moment, \(item.groupLocales.count) passes",
                                    systemImage: "rectangle.stack"
                                )
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            }
                            if let speaker = item.row.speaker,
                               position == 0 || merged[position - 1].row.speaker != speaker {
                                Text(speaker)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(item.row.locale)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                if let stamp = item.row.stamp {
                                    Text(stamp)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                if item.isBilingual {
                                    Text("bilingual")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tint)
                                }
                                if meeting.isSegmentUnclear(item.id) {
                                    Text("unclear")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                        .accessibilityLabel("Marked unclear. Its words were not guessed or rewritten.")
                                }
                                Text(item.row.text)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                } header: {
                    Text("Transcript")
                        .textCase(nil)
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("One timeline across every recognition pass, ordered by the recorded time. Lines grouped under a language pair are the same moment recognized twice — one conversation, not two speakers — and duplicates are marked bilingual rather than dropped. \"Speaker 1\", \"Speaker 2\" are anonymous turns and appear only where the on-device diarizer produced one; an unlabelled line was not attributed to anyone. Live captures delete temporary audio after transcription; queued work keeps it until you remove it in Settings. Naming a speaker never changes the transcript text.")
                        if let note = meeting.speakerDiarizationNote {
                            Text(note)
                        }
                    }
                }
            }
        }
        .navigationTitle(meeting.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    ShareLink(item: MeetingMarkdown(meeting: meeting), preview: SharePreview(meeting.title)) {
                        Label("Export Markdown", systemImage: "square.and.arrow.up")
                    }
                    Button("Rename", systemImage: "pencil") {
                        draftTitle = meeting.title
                        renaming = true
                    }
                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } label: {
                    Label("Meeting Actions", systemImage: "ellipsis.circle")
                }
            }
        }
        .alert("Rename Meeting", isPresented: $renaming) {
            TextField("Title", text: $draftTitle)
            Button("Save") {
                guard !trimmedTitle.isEmpty else { return }
                onRename(meeting.id, trimmedTitle)
            }
            .disabled(trimmedTitle.isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete Meeting?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) {
                dismiss()
                onDelete(meeting.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes the meeting and its transcripts.")
        }
    }
}

struct MeetingMarkdown: Transferable, Sendable {
    let meeting: MeetingRecord

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .text) { (export: MeetingMarkdown) in
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("Meeting-\(UUID().uuidString).md")
            try Data(export.markdown.utf8).write(to: file, options: [.atomic, .completeFileProtection])
            return SentTransferredFile(file)
        }
    }

    var markdown: String {
        var document = "# \(heading(meeting.title))\n\n\(meeting.createdAt.ISO8601Format())\n"
        // Export includes the available summary, identified as generated,
        // with missing information stated explicitly.
        document += "\n## Summary\n\n"
        if let summary = meeting.displaySummary {
            document += "\(summary)\n\n_Generated on-device from the transcript below._\n"
        } else if meeting.hasTranscriptText {
            document += "No on-device summary has been generated for this meeting yet.\n"
        } else {
            document += "No summary is available: no transcript text was saved for this meeting.\n"
        }
        if meeting.passes.isEmpty {
            document += "\nNo transcripts available.\n"
        }
        for (index, pass) in meeting.passes.enumerated() {
            document += "\n## \(heading(pass.locale))\n\n"
            guard !pass.text.isEmpty else {
                document += "No final speech recognized.\n"
                continue
            }
            // Speaker evidence is stored out of band, so the exported body is
            // rebuilt from the same rows the screen shows. It stays inside a
            // fence: line text is never reflowed or escaped.
            let rows = meeting.transcriptRows(passIndex: index)
            let body = meeting.hasSpeakerTurns && !rows.isEmpty
                ? rows.map { row in
                    [row.speaker.map { "\($0): " }, row.stamp.map { "[\($0)] " }, row.text]
                        .compactMap { $0 }
                        .joined()
                }.joined(separator: "\n")
                : pass.text
            var fence = "```"
            while body.contains(fence) {
                fence += fence
            }
            document += "\(fence)\n\(body)\n\(fence)\n"
        }
        return document
    }

    private func heading(_ text: String) -> String {
        let singleLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let markdownPunctuation = "\\`*_{}[]<>()#+-.!|&~"
        return singleLine.reduce(into: "") { escaped, character in
            if markdownPunctuation.contains(character) {
                escaped.append("\\")
            }
            escaped.append(character)
        }
    }
}
