import Foundation

// Downstream writeback (Build 44).
//
// The pure bridge that turns verified downstream observations back into
// user-visible occurrences. No model, no SQLite, no app types: the SpeechProbe
// layer maps these occurrences onto ProposedActionItem (and, later, the recap).
//
// The reducer already owns the state machine (request → pending, commitment →
// open, hold → blocked, complete → done, cancel → cancelled, decision →
// decided), so the writeback only has to (a) group stored observations by their
// occurrence key in first-seen order and (b) lift the verbatim trigger text into
// a provisional subject. Proposals and corrections are deliberately not tasks:
// the state reducer leaves them stateless, so they do not surface here — they
// remain available as raw evidence for the review UI.

enum DownstreamWriteback {
    /// One reconciled occurrence: its track key, final state, and the verbatim
    /// subject line it was first spoken on.
    struct Occurrence: Equatable, Sendable {
        let trackKey: String
        let state: DownstreamOccurrenceState
        let subject: String
        let segmentID: String
        let speakerOrdinal: Int?
    }

    /// Groups stored observations by their track key (first-seen order), runs
    /// the reducer, and returns one occurrence per key with a resolved state.
    /// A key the reducer leaves stateless (a lone proposal or correction) is
    /// omitted — it is not work yet.
    static func occurrences(_ stored: [DownstreamStoredObservation]) -> [Occurrence] {
        var order: [String] = []
        var groups: [String: [DownstreamStoredObservation]] = [:]
        for observation in stored {
            if groups[observation.trackKey] == nil { order.append(observation.trackKey) }
            groups[observation.trackKey, default: []].append(observation)
        }
        let events = stored.map { (trackKey: $0.trackKey, kind: $0.kind) }
        let states = DownstreamStateReducer.apply(events)
        return order.compactMap { key in
            guard let state = states[key],
                  let first = groups[key]?.first else { return nil }
            return Occurrence(
                trackKey: key,
                state: state,
                subject: first.text,
                segmentID: first.segmentID,
                speakerOrdinal: first.speakerOrdinal
            )
        }
    }

    /// A deterministic excerpt recap: one verbatim subject per occurrence with
    /// its closed-vocabulary state label. This is the fallback when prose
    /// generation fails; it never rewords the transcript.
    static func summaryLines(_ occurrences: [Occurrence]) -> String {
        guard !occurrences.isEmpty else { return "" }
        return occurrences.map { "• \($0.subject) — \($0.state.rawValue)" }
            .joined(separator: "\n")
    }
}