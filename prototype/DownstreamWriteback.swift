import Foundation
import CryptoKit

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

    /// A stable, deterministic occurrence id derived from the occurrence key
    /// (source + the line the request/decision was anchored on). Re-running a
    /// scan rewrites the same id, never duplicates; identity is provenance, not
    /// a similarity score.
    static func occurrenceID(for trackKey: String) -> UUID {
        let digest = SHA256.hash(data: Data(trackKey.utf8))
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

    /// Promotes reconciled occurrences into persistent, state-bearing records
    /// with a stable id. Per-source for now: cross-recording identity resolution
    /// (the model-assisted resolve pass) is layered on later without losing
    /// these bars — the store already keys them by a stable id, not by words.
    static func reconcile(
        _ stored: [DownstreamStoredObservation],
        sourceID: String
    ) -> [DownstreamOccurrence] {
        occurrences(stored).map { occurrence in
            DownstreamOccurrence(
                id: occurrenceID(for: occurrence.trackKey),
                project: sourceID,
                subject: occurrence.subject,
                state: occurrence.state,
                confirmedOwner: nil
            )
        }
    }
}