import Foundation

// Downstream action-item mapping (Build 44).
//
// The final pure step between a reconciled `DownstreamWriteback.Occurrence`
// and the cited `ProposedActionItem` the app already knows how to display. No
// model, no SQLite, no app state: the same `CommitmentSpotter` cue tables that
// drive the deterministic spotter derive the owner and due date from the
// verbatim subject, so a downstream item never claims an owner or deadline the
// transcript did not ground.
//
// Ownership stays a label or nil here. The synthetic segment carries no
// speaker attribution, so a first-person promise keeps an unknown owner rather
// than being promoted to a person; `ActionItemTriage` assigns Mine / Others /
// Needs review later when the caller has meeting speaker evidence.
//
// Decisions are surfaced with `isDecision == true` instead of being dropped:
// the writeback layer decides whether a decision becomes a task or a recap
// line. Cancelled occurrences and empty subjects never produce an item.

enum DownstreamActionMapping {
    /// One occurrence ready to become a `ProposedActionItem`, plus the two
    /// facts the writeback layer needs to route it: whether the work is
    /// already complete and whether it is a decision rather than an action.
    struct MappedItem: Equatable, Sendable {
        /// Verbatim subject, outer whitespace trimmed.
        let text: String
        /// Verbatim subject, cited as the item's evidence.
        let evidence: String
        /// Stable id of the transcript segment the subject came from.
        let sourceID: String
        /// Verbatim subject line the citation resolves against.
        let sourceText: String
        /// Grounded owner label from the spotter, or nil when unknown.
        let owner: String?
        /// Verbatim due span read by the spotter, or nil when absent.
        let due: String?
        /// True only for a reconciled `.done` occurrence.
        let completed: Bool
        /// True for a `.decided` occurrence or explicit decision wording.
        let isDecision: Bool
    }

    /// Maps reconciled occurrences onto candidates, preserving input order.
    /// Skips `.cancelled` occurrences and subjects that are empty after
    /// trimming; every other state yields exactly one item. Deterministic for a
    /// given input, reference date, and calendar.
    static func map(
        _ occurrences: [DownstreamWriteback.Occurrence],
        referenceDate: Date,
        calendar: Calendar
    ) -> [MappedItem] {
        occurrences.compactMap { occurrence in
            guard occurrence.state != .cancelled else { return nil }
            let text = occurrence.subject
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }

            // A self-contained single-segment transcript with no speaker
            // attribution: the spotter can read cue wording and dates, but it
            // can never assign a speaker id or infer a person from context.
            let segment = TranscriptSegment(
                id: occurrence.segmentID,
                locale: "en-US",
                lineIndex: 0,
                text: text,
                timestamp: nil,
                timing: nil,
                speakerTurnID: nil,
                speakerLabel: nil,
                speakerOrdinal: nil,
                speakerName: nil,
                speakerIsSelf: false
            )
            let spot = CommitmentSpotter.spot(
                in: [segment],
                referenceDate: referenceDate,
                calendar: calendar
            ).first

            let owner: String?
            if let spot {
                owner = spot.ownerLabel
                    ?? (spot.owner == .unknown ? nil : spot.ownerLabel)
            } else {
                owner = nil
            }

            return MappedItem(
                text: text,
                evidence: occurrence.subject,
                sourceID: occurrence.segmentID,
                sourceText: occurrence.subject,
                owner: owner,
                due: spot?.dueText,
                completed: occurrence.state == .done,
                isDecision: occurrence.state == .decided || spot?.type == .decision
            )
        }
    }

    /// Builds unconfirmed, untriaged `ProposedActionItem`s from mapped items.
    /// `assignment` and `review` are left for later layers; `completed` stays
    /// nil so the writeback layer owns completion moves. The caller still has
    /// `completed` and `isDecision` on the `MappedItem` to route each entry.
    static func proposedItems(_ items: [MappedItem]) -> [ProposedActionItem] {
        items.map { item in
            ProposedActionItem(
                id: UUID(),
                text: item.text,
                evidence: item.evidence,
                sourceID: item.sourceID,
                sourceText: item.sourceText,
                owner: item.owner,
                due: item.due,
                confirmed: false
            )
        }
    }
}
