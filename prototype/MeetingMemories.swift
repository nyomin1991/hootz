import Foundation

// The Memories fact layer (Omi parity, foundation only).
//
// A "memory fact" is one short, durable claim about the founder or their
// world — "Prefers async standups", "Runs the Singapore office" — that
// outlives the meeting it came from. Facts are a *derived* layer, like the
// summary and person references: they never rewrite a transcript, a note, or
// a meeting title, and every derived fact keeps a provenance link back to the
// record (and, when it can, the exact segment) it was read from.
//
// This file is pure Foundation and deterministic on purpose. It holds only:
//   1. the stored shape (`MemoryFact` + `MemoryFactSource`),
//   2. conservative near-duplicate detection,
//   3. the review-state machine (suggested → confirmed / rejected, edit,
//      delete) expressed as value-returning functions,
//   4. `MemoryFactPlan`: the pure result of "given the facts already stored,
//      what should be added, and what was dropped as already known".
//
// What is deliberately NOT here yet: fact *extraction*. Turning a transcript
// into candidate facts needs a grounded LLM pass (the same claim-wise
// validation `MeetingSummary.swift` already applies to summaries: an exact
// quoted span, a source record, and a conservative rejection rule). That pass
// arrives in a later slice and reuses the existing summarizer engine; it will
// hand its accepted candidates to `MemoryFactPlanner.plan(existing:incoming:)`
// as `.suggested` facts. Until then this layer is exercised only by manual
// facts and tests, which is fine: a manual fact is first-class, not a
// placeholder.
//
// Grounding rules (mirroring the summary/person-reference philosophy):
// - A fact is stored with a source. `MemoryFactSource.link` names the meeting
//   or note it came from and `segmentID` narrows it to one transcript line
//   (`TranscriptSegment.stableID`, e.g. "en-US:7"). A derived fact without a
//   resolvable source is not reviewable and must not be produced. The exact
//   quoted span is stored on the fact (`evidence`), so "is this still the
//   cited line I read?" is answered from storage, without a model.
// - A manual fact is authored by the founder and may cite the record it was
//   typed in, or no record at all.
// - Facts never mutate their source, and a derived fact never replaces the
//   transcript line it quotes: the line stays the evidence, the fact is a
//   claim about it. Editing a derived fact's text therefore invalidates its
//   own review (it drops back to `.suggested`), because the stored words no
//   longer match the cited span.
// - Deduplication is conservative: two facts are the same only inside one
//   source record, and only when their normalized keys are equal or one key
//   is a whole-word run inside the other (at least four words). A same-sounding
//   fact cited from a *different* meeting stays a separate fact, because each
//   one is evidence for a different moment.
// - A stored fact is never silently overwritten: an incoming duplicate is
//   dropped and the existing fact — with its citation and its review state —
//   is kept.

// MARK: - Category and review state

/// Where a memory fact came from, mirroring Omi's three buckets.
///
/// - `interesting`: a durable personal/work preference or observation the
///   founder would want remembered ("Prefers written follow-ups").
/// - `system`: a durable system/environment fact ("The team ships on
///   Thursdays", "Uses Figma for design review").
/// - `manual`: typed or confirmed by the founder. Manual facts are
///   first-class: they do not need a model pass, they enter as `.confirmed`,
///   and an edit does not send them back for review.
enum MemoryFactCategory: String, Codable, Hashable, Sendable, CaseIterable {
    case interesting
    case system
    case manual
}

/// Review state of one fact. `suggested` is the only state a derived fact may
/// be created in; `confirmed` means the founder accepted it; `rejected` keeps
/// the fact (and its provenance) so the same claim is not suggested again but
/// can still be reopened deliberately.
enum MemoryFactReviewState: String, Codable, Hashable, Sendable, CaseIterable {
    case suggested
    case confirmed
    case rejected
}

// MARK: - Provenance

/// Where a fact was read from: the record it belongs to, plus the exact
/// transcript segment when one line is the evidence.
///
/// `segmentID` is never invented — it is the same `"locale:lineIndex"` id the
/// transcript, citations, and corrections already use, so a fact can be
/// re-checked against the line it quotes. A note fact leaves it nil.
struct MemoryFactSource: Codable, Hashable, Sendable {
    var link: MemoryLink
    /// Exact transcript segment evidence (`TranscriptSegment.stableID`), or
    /// nil when the fact is about the record as a whole (always nil for notes).
    var segmentID: String?

    init(link: MemoryLink, segmentID: String? = nil) {
        self.link = link
        self.segmentID = segmentID
    }

    init(kind: MemoryKind, id: UUID, segmentID: String? = nil) {
        self.init(link: MemoryLink(kind: kind, id: id), segmentID: segmentID)
    }

    static func meeting(_ id: UUID, segmentID: String? = nil) -> MemoryFactSource {
        MemoryFactSource(kind: .meeting, id: id, segmentID: segmentID)
    }

    static func note(_ id: UUID, segmentID: String? = nil) -> MemoryFactSource {
        MemoryFactSource(kind: .note, id: id, segmentID: segmentID)
    }

    var kind: MemoryKind { link.kind }
    var recordID: UUID { link.id }
}

// MARK: - Stored fact

/// One short, durable, reviewable claim.
///
/// `text` is the whole claim (never a transcript dump); `source` is where it
/// was read; `state` is the founder's review verdict. Both timestamps are
/// set by the layer that writes the fact — this type never reads the clock.
struct MemoryFact: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var category: MemoryFactCategory
    var text: String
    /// Provenance. Nil only for a manual fact the founder typed outside any
    /// record; a derived fact always carries one.
    var source: MemoryFactSource?
    var state: MemoryFactReviewState
    var createdAt: Date
    var updatedAt: Date
    /// The exact span of the cited transcript line this fact was read from,
    /// copied from the source text (never from the model's reply). It is what
    /// makes staleness checkable: when the cited line no longer contains this
    /// span, the fact's evidence is gone and the review UI must say so.
    /// Nil for a manual fact with no citation, and for facts stored by earlier
    /// builds (the field is additive, so old payloads decode with nil).
    var evidence: String?

    init(
        id: UUID = UUID(),
        category: MemoryFactCategory,
        text: String,
        source: MemoryFactSource?,
        state: MemoryFactReviewState,
        createdAt: Date,
        updatedAt: Date,
        evidence: String? = nil
    ) {
        self.id = id
        self.category = category
        self.text = text
        self.source = source
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.evidence = evidence
    }

    /// A fact authored by the founder. It is confirmed on arrival and keeps
    /// whatever record it was typed in as provenance (nil is allowed).
    static func manual(
        _ text: String,
        source: MemoryFactSource? = nil,
        now: Date,
        id: UUID = UUID()
    ) -> MemoryFact {
        MemoryFact(
            id: id,
            category: .manual,
            text: text,
            source: source,
            state: .confirmed,
            createdAt: now,
            updatedAt: now
        )
    }

    var isManual: Bool { category == .manual }

    /// Whether this fact still points at something reviewable. Deterministic:
    /// it checks shape, not storage. A caller with the records in hand can go
    /// further and confirm the id still exists.
    var hasProvenance: Bool { source != nil }
}

// MARK: - Review-state transitions

extension MemoryFact {
    /// Accepts the fact. A rejected fact may be confirmed directly; that is
    /// the explicit reversal of a rejection. Confirming a confirmed fact is a
    /// no-op (`nil`) so `updatedAt` does not churn.
    func confirming(at now: Date) -> MemoryFact? {
        guard state != .confirmed else { return nil }
        var updated = self
        updated.state = .confirmed
        updated.updatedAt = now
        return updated
    }

    /// Rejects the fact, keeping its text and provenance so the claim is
    /// remembered as declined (and deduplicated against later suggestions)
    /// and can be reopened. Rejecting a rejected fact is a no-op (`nil`).
    func rejecting(at now: Date) -> MemoryFact? {
        guard state != .rejected else { return nil }
        var updated = self
        updated.state = .rejected
        updated.updatedAt = now
        return updated
    }

    /// Sends a decided fact back for review. `nil` when it is already
    /// suggested. Reopening never changes the text or provenance.
    func reopening(at now: Date) -> MemoryFact? {
        guard state != .suggested else { return nil }
        var updated = self
        updated.state = .suggested
        updated.updatedAt = now
        return updated
    }

    /// Edits the founder-visible wording and/or category.
    ///
    /// A derived fact returns to `.suggested`: its stored words no longer
    /// match the span it cites, so the founder must accept the new wording.
    /// A manual fact stays `.confirmed`, because the founder *is* its source.
    /// Blank or unchanged input is a no-op (`nil`). The source is never
    /// touched, so an edit cannot break or forge the citation.
    func editing(
        text newText: String,
        category newCategory: MemoryFactCategory,
        at now: Date
    ) -> MemoryFact? {
        guard let normalized = MemoryFactPlanner.normalizedText(newText) else { return nil }
        guard normalized != text || newCategory != category else { return nil }
        var updated = self
        updated.text = normalized
        updated.category = newCategory
        updated.state = newCategory == .manual ? .confirmed : .suggested
        updated.updatedAt = now
        return updated
    }
}

// MARK: - Plan and planner

/// One incoming fact that was not added because the claim is already stored in
/// the same source record. `existingID` is the fact that won — the caller may
/// show "already known" against it, and must not overwrite it.
struct MemoryFactDuplicate: Equatable, Sendable {
    let incoming: MemoryFact
    let existingID: UUID
}

/// The pure result of merging incoming candidates into the stored fact list.
///
/// Nothing here mutates storage: the caller applies `insertions` (and only
/// those) and may report `duplicates` / `invalid` honestly.
struct MemoryFactPlan: Equatable, Sendable {
    /// Facts to add, in incoming order, already normalized and stamped.
    /// Derived facts are forced to `.suggested`; manual facts arrive
    /// `.confirmed`. Every insertion keeps its own provenance.
    let insertions: [MemoryFact]
    /// Incoming claims already known in the same source record, with the id of
    /// the stored fact that already holds them.
    let duplicates: [MemoryFactDuplicate]
    /// Incoming claims with no usable text after normalization.
    let invalid: [MemoryFact]
    /// The stored list after applying `insertions`, for callers that persist
    /// the whole array.
    let resultingFacts: [MemoryFact]

    var hasChanges: Bool { !insertions.isEmpty }
}

/// Deterministic fact merge, dedup, ordering, and deletion.
///
/// Pure Foundation: no store, no UI, no model, no clock (the caller passes
/// `now`). Every rule here is host-testable, which is why extraction can be
/// wired in later without moving any of this logic.
enum MemoryFactPlanner {
    /// Longest accepted fact, in characters. Longer input is truncated rather
    /// than rejected, so a paste never silently disappears.
    static let maxTextLength = 280

    /// Shortest word count for the containment half of near-duplicate
    /// detection. Below this, two different claims can share a phrase by
    /// accident ("ships on Thursdays"), so only exact keys collapse.
    static let minimumContainedWords = 4

    /// Trimmed, whitespace-collapsed text capped at `maxTextLength`; nil when
    /// nothing is left.
    static func normalizedText(_ raw: String) -> String? {
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let capped = String(collapsed.prefix(maxTextLength)).trimmingCharacters(in: .whitespaces)
        return capped.isEmpty ? nil : capped
    }

    /// Case- and whitespace-insensitive comparison key, mirroring
    /// `MeetingRecord.duplicateKey`: lowercase, single spaces, outer
    /// punctuation stripped. Used only to notice that two facts say the same
    /// thing; it never rewrites stored text.
    static func normalizedKey(_ text: String) -> String {
        let folded = text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return folded.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
    }

    /// Conservative near-duplicate test: equal normalized keys, or the
    /// shorter key appearing as a whole-word run inside the longer one when
    /// the shorter key is at least `minimumContainedWords` words. Word
    /// boundaries are enforced, so "ships on the 4th" does not match
    /// "ships on the 4th floor plan".
    static func isNearDuplicate(_ first: String, _ second: String) -> Bool {
        let left = normalizedKey(first)
        let right = normalizedKey(second)
        guard !left.isEmpty, !right.isEmpty else { return false }
        if left == right { return true }
        let (shorter, longer) = left.count <= right.count ? (left, right) : (right, left)
        guard shorter.split(separator: " ").count >= minimumContainedWords else { return false }
        return " \(longer) ".contains(" \(shorter) ")
    }

    /// Whether two provenance values describe the same record (segment ids are
    /// ignored: a re-read of the same meeting from another line is still the
    /// same record for dedup purposes). Nil sources only match nil.
    static func sameRecord(_ first: MemoryFactSource?, _ second: MemoryFactSource?) -> Bool {
        switch (first, second) {
        case (nil, nil): return true
        case (let left?, let right?): return left.link == right.link
        default: return false
        }
    }

    /// Merge `incoming` into `existing`, dropping claims already stored in the
    /// same record. Stored facts are never modified — not their text, not
    /// their citation, not their review state — so a re-run of extraction is
    /// idempotent and cannot downgrade a confirmation.
    static func plan(
        existing: [MemoryFact],
        incoming: [MemoryFact],
        now: Date
    ) -> MemoryFactPlan {
        var accepted = existing
        var insertions: [MemoryFact] = []
        var duplicates: [MemoryFactDuplicate] = []
        var invalid: [MemoryFact] = []

        for draft in incoming {
            guard let fact = normalizedFact(draft, now: now) else {
                invalid.append(draft)
                continue
            }
            // An exact id collision counts as already known, so a retried write
            // cannot produce two facts with one identity.
            if let sameID = accepted.first(where: { $0.id == fact.id }) {
                duplicates.append(MemoryFactDuplicate(incoming: fact, existingID: sameID.id))
                continue
            }
            if let match = accepted.first(where: {
                sameRecord($0.source, fact.source) && isNearDuplicate($0.text, fact.text)
            }) {
                duplicates.append(MemoryFactDuplicate(incoming: fact, existingID: match.id))
                continue
            }
            accepted.append(fact)
            insertions.append(fact)
        }

        return MemoryFactPlan(
            insertions: insertions,
            duplicates: duplicates,
            invalid: invalid,
            resultingFacts: existing + insertions
        )
    }

    /// Normalizes one candidate and forces the arrival review state: derived
    /// facts can only enter as `.suggested`, manual facts enter `.confirmed`.
    /// Timestamps are stamped from `now`; the id is preserved so a caller can
    /// address the fact it just proposed.
    static func normalizedFact(_ draft: MemoryFact, now: Date) -> MemoryFact? {
        guard let text = normalizedText(draft.text) else { return nil }
        var fact = draft
        fact.text = text
        fact.state = draft.category == .manual ? .confirmed : .suggested
        fact.createdAt = now
        fact.updatedAt = now
        return fact
    }

    /// Explicit deletion: the fact is removed from the stored list. Deletion is
    /// deliberately not a review state — it discards the row — so the
    /// reversible path for "not this one" is `rejecting(at:)`, which keeps the
    /// provenance and the memory that the claim was declined. Unknown ids are
    /// ignored.
    static func deleting(_ id: UUID, from facts: [MemoryFact]) -> [MemoryFact] {
        facts.filter { $0.id != id }
    }

    static func deleting(_ ids: Set<UUID>, from facts: [MemoryFact]) -> [MemoryFact] {
        facts.filter { !ids.contains($0.id) }
    }

    /// Deterministic display order: confirmed first, then suggested, then
    /// rejected; inside a state newest first, then by id. Rejected facts are
    /// included so a UI can offer "reopen"; use `visible` to hide them.
    static func ordered(_ facts: [MemoryFact]) -> [MemoryFact] {
        facts.sorted { left, right in
            let leftRank = rank(left.state)
            let rightRank = rank(right.state)
            if leftRank != rightRank { return leftRank < rightRank }
            if left.createdAt != right.createdAt { return left.createdAt > right.createdAt }
            return left.id.uuidString < right.id.uuidString
        }
    }

    /// Facts a reader should see: everything except rejected ones.
    static func visible(_ facts: [MemoryFact]) -> [MemoryFact] {
        ordered(facts.filter { $0.state != .rejected })
    }

    private static func rank(_ state: MemoryFactReviewState) -> Int {
        switch state {
        case .confirmed: return 0
        case .suggested: return 1
        case .rejected: return 2
        }
    }
}
