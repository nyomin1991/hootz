import Foundation

// Downstream orchestrator shared contract (Build 42).
//
// This file is the coordination artifact for the three new workers:
//   DownstreamLedger.swift      — SQLite store, transactions, claims, spec
//   DownstreamInference.swift   — range planning, guided/JSON schemas, prompts
//   DownstreamCoordinator.swift — scheduling, admission, backend selection
//
// It is deliberately free of any model call, SQLite call, and SwiftUI. Types
// here are the stable vocabulary every other file imports. Change a name here
// and every caller must follow, so keep the surface small and the comments
// authoritative.
//
// Coverage convention: a core is an INCLUSIVE half-closed integer range over
// an ordered segment list. `lo...hi` is inclusive (matches replay.py), where lo
// and hi are 0-based indices. A picked trigger line is represented two ways:
//   - Inference renders request-local 1-based line numbers ("CORE 1 | text")
//     so the model points before we write anything;
//   - Ledger stores the resolved 0-based segment index plus the stable
//     `TranscriptionJob`/`MeetingRecord` provenance it came from.
//
// Kind wire values match the MemoryLab probe and replay.py (`commit` == an
// accepted commitment) so the Swift spec, the Python reference, and any log
// all speak the same vocabulary.

// MARK: - Change and relation kinds

/// The eight explicit conversational changes a scan can emit. `commitment`
/// persists with the wire token "commit" to match replay.py and the
/// `ContentView.swift` guided schema. Being a closed Swift enum, an unknown
/// token can never reach the store (it fails decode instead).
enum DownstreamChangeKind: String, Codable, CaseIterable, Sendable {
    case request
    case commitment = "commit"
    case proposal
    case decision
    case hold
    case cancel
    case complete
    case correction
}

/// How one mention relates to an occurrence. Never used as a guessed identity.
enum DownstreamRelationKind: String, Codable, CaseIterable, Sendable {
    case accepts
    case revises
    case blocks
    case completes
    case repeats
    case cancels
    case unrelated
}

/// The current state of one task or decision occurrence after reconciliation.
enum DownstreamOccurrenceState: String, Codable, Sendable {
    case pending
    case open
    case blocked
    case done
    case cancelled
    case decided
}

// MARK: - Source model

/// Provenance of one downstream run. A meeting is the canonical transcript;
/// the downstream source is a stable, generation-stamped view over it.
/// `captureZoneIdentifier` is an IANA time zone id (String) because TimeZone is
/// not Codable-friendly; nil means relative dates like "tomorrow" cannot be
/// resolved against a day boundary.
struct DownstreamSourceIdentity: Codable, Equatable, Sendable {
    /// The meeting this source reads from (matches MeetingRecord.id).
    var meetingID: UUID
    /// Stable internal source id unique to this recording (never the meeting
    /// title or a re-usable UUID; UUID reused nowhere else).
    var sourceID: String
    /// Monotonic generation of the downstream evidence, bumped on any
    /// transcript-affecting edit. Independent of display-only changes.
    var generation: Int
    /// Capture instant when known; import time is recorded separately and is
    /// never substituted here for "when this happened".
    var captureInstant: Date?
    /// IANA zone identifier, nil when unknown.
    var captureZoneIdentifier: String?
    /// Import time, distinct from captureInstant.
    var importedAt: Date
}

/// One indexed transcript unit a scan reads. `revision` is the content
/// revision that produced this text; a later correction invalidates jobs whose
/// source snapshot predates it.
struct DownstreamSegmentRef: Codable, Equatable, Sendable {
    /// Stable segment id (matches TranscriptSegment.id). Never regenerated.
    var segmentID: String
    /// 0-based position in the source's ordered segment list.
    var index: Int
    /// Content revision at scan time (meeting.transcriptRevision or equivalent).
    var revision: Int
    var speakerOrdinal: Int?
    /// Optional media time bounds in seconds; a coarse or missing span means a
    /// tap-to-play must fall back to the containing segment.
    var startSeconds: Double?
    var endSeconds: Double?
}

/// A transcript line as the pipeline reads it: its stable provenance ref plus
/// the exact stored text. `DownstreamSegmentRef` deliberately carries
/// provenance only (no text), so ingestion, rendering and search operate on
/// these pairs. The text is never copied into a stored outcome; conclusions
/// keep only their source refs.
struct DownstreamLine: Equatable, Sendable {
    let ref: DownstreamSegmentRef
    let text: String
}

/// An inclusive core: `lo...hi` over the source's ordered segment indices.
/// Reference windows are derived, never stored (see DownstreamInference).
struct DownstreamCoreRange: Codable, Equatable, Sendable {
    var meetingID: UUID
    var generation: Int
    var lo: Int
    var hi: Int
}

// MARK: - Inference output

/// One model-selected change: a request-local line, its kind, and the earlier
/// related request-local line (0 when none). Line numbers are request-local
/// (1-based) so the model never authors database ids or long quotes.
struct DownstreamPick: Codable, Equatable, Sendable {
    var line: Int
    var kind: DownstreamChangeKind
    var prior: Int

    /// resolves to 0-based segment index: request-local line 1 == core.lo.
    func segmentIndex(in core: DownstreamCoreRange) -> Int {
        core.lo + line - 1
    }

    func priorSegmentIndex(in core: DownstreamCoreRange) -> Int? {
        prior == 0 ? nil : core.lo + prior - 1
    }
}

/// The wrapper a scan returns. Kept identical in shape across Apple guided
/// output and Qwen strict JSON so one validator serves both.
struct DownstreamPicks: Codable, Equatable, Sendable {
    var changes: [DownstreamPick]

    static let maximumChanges = 6
}

// MARK: - Knowledge highlights (Pass 3)

/// The Pass 3 knowledge kinds a highlight scan can emit. Closed so an unknown
/// wire token can never reach the store (it fails decode instead). The prompt
/// guide and display labels close over this enum from DownstreamHighlights.swift.
enum DownstreamHighlightKind: String, Codable, CaseIterable, Sendable {
    case fact
    case preference
    case idea
    case question
    case risk
}

/// One knowledge highlight: the request-local CORE line and its kind.
struct DownstreamHighlight: Codable, Equatable, Sendable {
    var kind: DownstreamHighlightKind
    var line: Int

    /// Resolves to the 0-based segment index: request-local line 1 == core.lo.
    func segmentIndex(in core: DownstreamCoreRange) -> Int {
        core.lo + line - 1
    }
}

/// The wrapper a highlight scan returns. Kept identical in shape across Apple
/// guided output and Qwen strict JSON so one validator serves both.
struct DownstreamHighlights: Codable, Equatable, Sendable {
    var highlights: [DownstreamHighlight]

    /// At most three salient passages per topic/window. Also the Apple
    /// `.maximumCount` guide and the Qwen JSON contract cap.
    static let maximumHighlights = 3
}

/// One observation as stored plus its exact transcript text, for the writeback
/// layer that turns verified observations back into user-visible output. Not a
/// persisted row — a read shape shared by the ledger and the writeback.
struct DownstreamStoredObservation: Equatable, Sendable {
    let trackKey: String
    let kind: DownstreamChangeKind
    let index: Int
    let segmentID: String
    let speakerOrdinal: Int?
    let text: String
    let priorIndex: Int? = nil
}

// MARK: - Job model

enum DownstreamJobStage: String, Codable, Sendable {
    /// Primary scan: locate changes (request/commit/decision/hold/…).
    case locate
    /// Lower-priority knowledge sweep: fact/preference/idea/question/risk.
    case highlight
}

enum DownstreamJobState: String, Codable, Sendable {
    case queued
    case running
    case blocked
    case done
    /// Scanned with a valid empty answer AND published; not "nothing happened",
    /// but "no detectable change in this range".
    case empty
    /// The range produced six results or a truncated reply and was superseded
    /// by disjoint children. Never published as full coverage itself.
    case superseded
    /// Needs the user; the model result could not be validated or resolved.
    case review
}

/// One resumable unit of work. Uniqueness is enforced on the immutable input
/// identity (source, generation, lo, hi), not the mutable state, so a replay
/// after a crash idempotently lands on the same row.
struct DownstreamRangeJob: Codable, Equatable, Sendable {
    var id: Int64
    var sourceID: String
    var meetingID: UUID
    var generation: Int
    var stage: DownstreamJobStage
    var lo: Int
    var hi: Int
    var state: DownstreamJobState
    var attempt: Int
    /// Lease expiry tick. A fresh random token is issued per claim.
    var leaseToken: String?
    var leaseExpiresAt: Int64
    var retryAfter: Int64
    var parentJobID: Int64?
    var backend: DownstreamBackend?
}

// MARK: - Evidence model

/// One verified observation. `kind` and `clause` come from a validating scan;
/// `trackKey` is the occurrence identity it belongs to (supplied by the
/// resolver, never invented from bare words at scan time).
struct DownstreamObservation: Codable, Equatable, Sendable {
    var runID: Int64
    var triggerSegment: DownstreamSegmentRef
    /// 0-based index of the earlier related segment, when the pick carried one.
    var priorIndex: Int?
    var kind: DownstreamChangeKind
    var trackKey: String
    var clause: String?
    var effectiveAt: Date?
    var learnedAt: Date
}

/// One field-level citation: an observation field pointing back to an exact
/// supplied segment revision and optional span. Every contributing recording
/// is listed, so cross-recording inferences stay auditable.
struct DownstreamSupport: Codable, Equatable, Sendable {
    var observationField: String
    var segment: DownstreamSegmentRef
    var spanStart: Int?
    var spanEnd: Int?
}

/// A distinct task or decision instance, separate from any single mention.
/// Identity is a stable id plus the project/subject it represents; never a
/// normalized-words match alone.
struct DownstreamOccurrence: Codable, Equatable, Sendable {
    var id: UUID
    var project: String?
    var subject: String
    var state: DownstreamOccurrenceState
    var confirmedOwner: String?
}

/// A supported edge between two occurrences.
struct DownstreamRelation: Codable, Equatable, Sendable {
    var from: UUID
    var to: UUID
    var kind: DownstreamRelationKind
    var support: [DownstreamSupport]
    var confirmed: Bool
}

/// A user-reviewed change or suppression. User edits win over regeneration.
struct DownstreamReview: Codable, Equatable, Sendable {
    var id: UUID
    var observationField: String
    var previousValue: String?
    var replacementValue: String?
    var suppressed: Bool
    var reviewedAt: Date
}

/// Routine diagnostics. Never contains transcript text, prompts, names, quotes
/// or model responses.
struct DownstreamRunMetric: Codable, Equatable, Sendable {
    var jobID: Int64
    var backend: DownstreamBackend
    var elapsedMilliseconds: Int
    var inputTokens: Int?
    var outputTokens: Int?
    var errorClass: String?
    var thermalState: String?
    var completedAt: Date
}

// MARK: - Backend and issues

/// The model that produced a result. Apple on-device by default, Qwen3/MLX when
/// the user selected it. Branded "Qwen3" for display but keyed generically so a
/// different local runtime slots in.
enum DownstreamBackend: String, Codable, Sendable {
    case apple
    case qwen
}

/// Error classes a worker reports; distinct states for scheduling (rate limits
/// back off, capability blockers wait, cancellations never publish).
enum DownstreamIssue: Error, Equatable, Sendable {
    case unavailable(reason: String)
    case assetsUnavailable
    case unsupportedLanguage
    case rateLimited
    case contextExceeded
    case truncatedOutput
    case badReference
    case guardrail
    case refusal
    case cancelled
    case storeUnavailable
    case unknown(String)
}

// MARK: - Reconciliation reducer

/// Ports replay.py's `view()` state machine exactly, so the Swift ledger and
/// the Python reference agree on what "blocked", "done" and "decided" mean.
/// Input is source-ordered (by source time, never by inference time).
enum DownstreamStateReducer {
    static func apply(
        _ events: [(trackKey: String, kind: DownstreamChangeKind)]
    ) -> [String: DownstreamOccurrenceState] {
        var states: [String: DownstreamOccurrenceState] = [:]
        for (key, kind) in events {
            let old = states[key]
            switch kind {
            case .request where old == nil:
                states[key] = .pending
            case .commitment where old == nil || old == .pending:
                states[key] = .open
            case .hold where old == .open:
                states[key] = .blocked
            case .complete where old == .open || old == .blocked || old == .pending:
                states[key] = .done
            case .cancel where old == .open || old == .blocked || old == .pending:
                states[key] = .cancelled
            case .decision:
                states[key] = .decided
            default:
                break
            }
        }
        return states
    }
}