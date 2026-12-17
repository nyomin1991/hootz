import Foundation

// Standalone regression harness for the pure memory-fact rules in
// MeetingMemories.swift. No model is called and no record is touched: these
// checks cover category round-trip, provenance and segment-level provenance
// retention, conservative near-duplicate normalization, the review-state
// machine (suggested → confirmed → rejected, reopen, edit), explicit delete,
// and manual facts.
//
// Compile on a Mac with Xcode 27 (MeetingHistoryView.swift provides
// MeetingRecord, which MemoryModels.swift extends):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/ExtractiveSummarizer.swift \
//     prototype/check-memories.swift -o /tmp/hootz-check-memories
//   /tmp/hootz-check-memories

@main
struct CheckMemories {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        let meetingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
        let otherMeetingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
        let noteID = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let later = base.addingTimeInterval(600)

        func derived(
            _ text: String,
            category: MemoryFactCategory = .interesting,
            source: MemoryFactSource? = nil,
            state: MemoryFactReviewState = .suggested,
            id: UUID = UUID()
        ) -> MemoryFact {
            MemoryFact(
                id: id,
                category: category,
                text: text,
                source: source ?? MemoryFactSource.meeting(meetingID, segmentID: "en-US:3"),
                state: state,
                createdAt: base,
                updatedAt: base
            )
        }

        // MARK: Category round-trip

        for category in MemoryFactCategory.allCases {
            let data = try! JSONEncoder().encode(category)
            let decoded = try? JSONDecoder().decode(MemoryFactCategory.self, from: data)
            expect(decoded == category, "category \(category.rawValue) round-trips through JSON")
        }
        expect(MemoryFactCategory.allCases.count == 3,
               "three Omi categories are declared: interesting, system, manual")
        expect(MemoryFactCategory(rawValue: "interesting") == .interesting,
               "the interesting category keeps its Omi raw value")
        expect(MemoryFactCategory(rawValue: "manual") == .manual,
               "the manual category keeps its Omi raw value")
        expect(MemoryFactCategory(rawValue: "nonsense") == nil,
               "an unknown category does not decode")

        let segmentFact = derived("Prefers written follow-ups after calls.", category: .system)
        let factData = try! JSONEncoder().encode(segmentFact)
        let decodedFact = try? JSONDecoder().decode(MemoryFact.self, from: factData)
        expect(decodedFact == segmentFact, "a fact round-trips through JSON with its source")
        expect(decodedFact?.source?.segmentID == "en-US:3",
               "segment-level provenance survives JSON round-trip")
        expect(decodedFact?.source?.kind == .meeting,
               "the provenance kind survives JSON round-trip")

        // MARK: Provenance retention

        let source = MemoryFactSource.meeting(meetingID, segmentID: "en-US:3")
        let suggestion = derived("Runs the Singapore office.", source: source)
        expect(suggestion.source == source, "a fact keeps the source it was created with")

        let confirmed = suggestion.confirming(at: later)
        expect(confirmed?.source == source && confirmed?.source?.segmentID == "en-US:3",
               "confirming a fact keeps its segment-level provenance")
        expect(confirmed?.state == .confirmed, "confirming moves a suggested fact to confirmed")
        expect(confirmed?.createdAt == base && confirmed?.updatedAt == later,
               "confirming updates updatedAt and leaves createdAt alone")
        expect(confirmed?.text == suggestion.text,
               "confirming never rewrites the derived wording")

        let rejected = (confirmed ?? suggestion).rejecting(at: later)
        expect(rejected?.source == source, "rejecting a fact keeps its provenance")
        expect(rejected?.state == .rejected, "rejecting moves a confirmed fact to rejected")
        expect(rejected?.text == suggestion.text, "rejecting never rewrites the wording")

        let reopened = rejected?.reopening(at: later)
        expect(reopened?.state == .suggested && reopened?.source == source,
               "reopening a rejected fact restores review without losing provenance")

        // Derived facts arrive unconfirmed even if a caller pre-confirms them:
        // the planner is the gate that keeps review honest.
        let sneaky = derived("The team ships on Thursdays.", category: .system, state: .confirmed)
        let sneakyPlan = MemoryFactPlanner.plan(existing: [], incoming: [sneaky], now: later)
        expect(sneakyPlan.insertions.first?.state == .suggested,
               "an incoming derived fact is forced back to suggested")
        expect(sneakyPlan.insertions.first?.source == source,
               "an incoming derived fact keeps its provenance through the plan")

        // MARK: Segment-level provenance

        let lineSource = MemoryFactSource.meeting(meetingID, segmentID: "zh-CN:11")
        let lineFact = derived("Founder handles all pricing questions directly.", source: lineSource)
        expect(lineFact.source?.segmentID == "zh-CN:11",
               "a fact can cite one exact transcript line")
        expect(lineFact.source?.recordID == meetingID,
               "the segment citation keeps the owning meeting id")

        let noteSource = MemoryFactSource.note(noteID)
        let noteFact = derived("Design review happens in Figma.", category: .system, source: noteSource)
        expect(noteFact.source?.kind == .note && noteFact.source?.segmentID == nil,
               "a note fact cites the note and claims no transcript line")
        expect(MemoryFactPlanner.sameRecord(lineSource, MemoryFactSource.meeting(meetingID)),
               "two citations of one meeting share a dedup record scope")
        expect(!MemoryFactPlanner.sameRecord(lineSource, noteSource),
               "a meeting citation and a note citation are different record scopes")
        expect(!MemoryFactPlanner.sameRecord(nil, lineSource),
               "an unsourced fact does not scope-match a sourced one")
        expect(MemoryFactPlanner.sameRecord(nil, nil),
               "two unsourced facts share the unsourced scope")

        // MARK: Near-duplicate normalization

        expect(MemoryFactPlanner.normalizedKey("  Prefers   Async Standups! ") == "prefers async standups",
               "the dedup key is lowercase, whitespace-collapsed, punctuation-trimmed")
        expect(MemoryFactPlanner.isNearDuplicate("Prefers async standups.", "prefers  ASYNC standups"),
               "case, spacing, and trailing punctuation differences are the same claim")
        expect(MemoryFactPlanner.isNearDuplicate(
            "Runs the Singapore office and its hiring.",
            "Runs the Singapore office and its hiring on the fourth floor"
        ), "a longer restatement containing the whole shorter key is a near duplicate")
        expect(MemoryFactPlanner.isNearDuplicate("Ships on Thursdays", "ships on Thursdays"),
               "identical short keys still collapse")
        expect(!MemoryFactPlanner.isNearDuplicate("Ships on Thursdays", "ships on Thursdays at noon"),
               "a three-word key is too short for containment matching")
        expect(MemoryFactPlanner.isNearDuplicate("Ships on the 4th", "Ships on the 4th floor plan"),
               "a four-word key appearing whole inside a longer claim is a near duplicate")
        expect(!MemoryFactPlanner.isNearDuplicate("Prefers async standups", "Prefers written follow-ups"),
               "different claims with a shared verb do not collapse")
        expect(!MemoryFactPlanner.isNearDuplicate("", "anything"),
               "a blank key never matches")

        let existing = [derived("Prefers async standups.", state: .confirmed)]
        let duplicatePlan = MemoryFactPlanner.plan(
            existing: existing,
            incoming: [derived("prefers   ASYNC standups")],
            now: later
        )
        expect(duplicatePlan.insertions.isEmpty,
               "a normalized duplicate is not inserted")
        expect(duplicatePlan.duplicates.first?.existingID == existing[0].id,
               "a duplicate points at the stored fact that already has the claim")
        expect(duplicatePlan.resultingFacts == existing,
               "a duplicate leaves the stored fact untouched")

        let crossRecordPlan = MemoryFactPlanner.plan(
            existing: existing,
            incoming: [derived("Prefers async standups.",
                               source: MemoryFactSource.meeting(otherMeetingID, segmentID: "en-US:3"))],
            now: later
        )
        expect(crossRecordPlan.insertions.count == 1,
               "the same wording from a different meeting is a separate, cited fact")

        let rejectionGuardPlan = MemoryFactPlanner.plan(
            existing: [derived("Prefers async standups.", state: .rejected)],
            incoming: [derived("Prefers async standups.")],
            now: later
        )
        expect(rejectionGuardPlan.insertions.isEmpty,
               "a declined claim is not re-suggested from the same record")

        let blankPlan = MemoryFactPlanner.plan(
            existing: [],
            incoming: [derived("   \n  ")],
            now: later
        )
        expect(blankPlan.invalid.count == 1 && blankPlan.insertions.isEmpty,
               "a blank candidate is reported as invalid, not inserted")

        let idCollisionPlan = MemoryFactPlanner.plan(
            existing: existing,
            incoming: [derived("Something entirely new.", id: existing[0].id)],
            now: later
        )
        expect(idCollisionPlan.insertions.isEmpty,
               "a repeated id is treated as already stored, never duplicated")

        let longText = String(repeating: "a", count: MemoryFactPlanner.maxTextLength + 50)
        expect(MemoryFactPlanner.normalizedText(longText)?.count == MemoryFactPlanner.maxTextLength,
               "over-long fact text is truncated rather than dropped")

        // MARK: Review-state transitions and delete

        var ledger: [MemoryFact] = []
        let firstPlan = MemoryFactPlanner.plan(
            existing: ledger,
            incoming: [derived("Prefers written follow-ups.")],
            now: base
        )
        ledger = firstPlan.resultingFacts
        expect(ledger.count == 1 && ledger[0].state == .suggested,
               "a derived fact enters the ledger as suggested")

        // Editing a derived fact returns it to review.
        let edited = ledger[0].editing(text: "Prefers a written follow-up summary.", category: .interesting, at: later)
        expect(edited?.state == .suggested, "editing a derived fact sends it back to suggested")
        expect(edited?.text == "Prefers a written follow-up summary.",
               "editing a derived fact stores the new wording")
        expect(edited?.source == ledger[0].source,
               "editing a derived fact never moves its citation")
        expect(ledger[0].editing(text: ledger[0].text, category: ledger[0].category, at: later) == nil,
               "editing with no change is a no-op")
        expect(ledger[0].editing(text: "   ", category: .interesting, at: later) == nil,
               "editing to blank text is a no-op")

        ledger[0] = edited ?? ledger[0]
        ledger[0] = ledger[0].confirming(at: later) ?? ledger[0]
        expect(ledger[0].state == .confirmed, "the reviewed fact is confirmed")
        expect(ledger[0].confirming(at: later) == nil,
               "confirming an already confirmed fact is a no-op")
        expect(ledger[0].reopening(at: later)?.state == .suggested,
               "a confirmed fact can be reopened for review")
        ledger[0] = ledger[0].rejecting(at: later) ?? ledger[0]
        expect(ledger[0].state == .rejected, "the fact is rejected")
        expect(ledger[0].rejecting(at: later) == nil,
               "rejecting an already rejected fact is a no-op")
        expect(ledger[0].confirming(at: later)?.state == .confirmed,
               "a rejected fact can be explicitly confirmed, reversing the rejection")
        expect(MemoryFactPlanner.visible(ledger).isEmpty,
               "a rejected fact is hidden from the visible list")
        expect(MemoryFactPlanner.visible(ledger + [derived("Runs the Singapore office.", state: .confirmed)]).count == 1,
               "a confirmed fact is visible")

        let deleted = MemoryFactPlanner.deleting(ledger[0].id, from: ledger)
        expect(deleted.isEmpty, "deleting removes the fact from the stored list")
        expect(MemoryFactPlanner.deleting(UUID(), from: ledger).count == 1,
               "deleting an unknown id changes nothing")
        expect(ledger.count == 1, "the delete helper never mutates the caller's array")

        let ordering = MemoryFactPlanner.ordered([
            derived("Suggested newer.", id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!),
            derived("Rejected.", state: .rejected),
            MemoryFact(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                       category: .interesting, text: "Confirmed older.",
                       source: source, state: .confirmed,
                       createdAt: base.addingTimeInterval(-60), updatedAt: base),
            MemoryFact(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
                       category: .interesting, text: "Confirmed newer.",
                       source: source, state: .confirmed,
                       createdAt: base, updatedAt: base)
        ])
        expect(ordering.map(\.text) == ["Confirmed newer.", "Confirmed older.", "Suggested newer.", "Rejected."],
               "display order is confirmed, then suggested, then rejected, newest first within a state")

        // MARK: Manual facts

        let manual = MemoryFact.manual(
            "  Founder writes   the weekly investor note. ",
            source: MemoryFactSource.note(noteID),
            now: base
        )
        expect(manual.category == .manual && manual.state == .confirmed,
               "a manual fact is first-class: manual category, confirmed on arrival")
        expect(manual.source?.kind == .note && manual.source?.segmentID == nil,
               "a manual fact keeps the record it was typed in without inventing a line")
        expect(manual.isManual && manual.hasProvenance,
               "a manual fact is identifiable and keeps provenance")

        let manualPlan = MemoryFactPlanner.plan(existing: [], incoming: [manual], now: later)
        expect(manualPlan.insertions.count == 1 && manualPlan.insertions[0].state == .confirmed,
               "a manual fact enters the ledger confirmed")
        expect(manualPlan.insertions[0].text == "Founder writes the weekly investor note.",
               "manual fact text is normalized like any other fact")

        let manualEdit = manualPlan.insertions[0].editing(
            text: "Founder writes the monthly investor note.",
            category: .manual,
            at: later
        )
        expect(manualEdit?.state == .confirmed,
               "editing a manual fact stays confirmed because the founder is its source")
        expect(manualEdit?.text == "Founder writes the monthly investor note.",
               "editing a manual fact stores the new wording")

        let unsourced = MemoryFact.manual("Prefers short meetings.", now: base)
        expect(unsourced.source == nil && !unsourced.hasProvenance,
               "a manual fact typed outside a record is allowed and honest about having no source")
        let unsourcedDuplicate = MemoryFactPlanner.plan(
            existing: [unsourced],
            incoming: [MemoryFact.manual("prefers  short meetings", now: later)],
            now: later
        )
        expect(unsourcedDuplicate.insertions.isEmpty,
               "unsourced manual facts deduplicate in the unsourced scope")

        let recategorized = manualPlan.insertions[0].editing(
            text: manualPlan.insertions[0].text,
            category: .system,
            at: later
        )
        expect(recategorized?.state == .suggested,
               "moving a manual fact into a derived category re-opens review")
        expect(recategorized?.source == manualPlan.insertions[0].source,
               "re-categorizing never moves the citation")

        finish(checks: checks, failures: failures)
    }

    private static func finish(checks: Int, failures: [String]) -> Never {
        for failure in failures { print("FAIL: \(failure)") }
        print("Memory checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Category round-trip, provenance and segment citations, dedup normalization, review states, delete, and manual facts are intact.")
            exit(0)
        }
        exit(1)
        fatalError("unreachable")
    }
}
