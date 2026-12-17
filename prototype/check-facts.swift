import Foundation

// Standalone regression harness for the Build 23 memory-fact extraction and
// review rules. No model is called and no library is touched: the checks cover
// the facts prompt contract, the exact-quote grounding gate (an off-source or
// invented fact is dropped), noise rejection, category enforcement (a model may
// never author `manual`), the bounded fact count, provenance (meeting id plus
// the exact cited segment id and its quoted span), staleness after a correction,
// and the planner integration that makes regeneration idempotent without
// downgrading a confirmation.
//
// Compile on a Mac with Xcode 27 (MeetingHistoryView.swift provides
// MeetingRecord and ProposedActionItem; MemoryModels.swift provides
// TranscriptSegment):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/check-facts.swift \
//     -o /tmp/hootz-check-facts
//   /tmp/hootz-check-facts

@main
struct CheckFacts {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        let meetingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let later = base.addingTimeInterval(600)

        func meeting(_ text: String, id: UUID = UUID()) -> MeetingRecord {
            MeetingRecord(
                id: id,
                title: "Fixture",
                createdAt: Date(timeIntervalSince1970: 0),
                passes: [MeetingTranscriptPass(locale: "en-US", seconds: 20, text: text)]
            )
        }

        let sourceText = "[0s] I prefer async standups, daily calls eat my morning.\n"
            + "[4s] We ship on Thursdays.\n"
            + "[8s] Mm-hmm.\n"
            + "[12s] Thanks. Bye."
        let stored = meeting(sourceText, id: meetingID)
        let segments = stored.segments
        expect(segments.count == 4, "the fixture transcript parses into four cited lines")
        expect(segments[0].id == "en-US:0", "a cited segment keeps its stable id")

        func candidate(
            _ fact: String,
            sourceNumber: Int,
            quote: String,
            category: MemoryFactCategory = .interesting
        ) -> MemoryFactExtractor.Candidate {
            MemoryFactExtractor.Candidate(
                sourceNumber: sourceNumber,
                quote: quote,
                fact: fact,
                category: category
            )
        }

        // MARK: Prompt contract

        let prompt = MeetingSummarizer.factsPrompt(title: "Fixture", segments: segments)
        expect(prompt.contains("sourceNumber"), "the facts prompt asks for a 1-based source line")
        expect(prompt.contains("quote"), "the facts prompt asks for an exact quote")
        expect(prompt.contains("At most 8 facts"), "the facts prompt bounds the number of facts")
        expect(prompt.contains("interesting") && prompt.contains("system"),
               "the facts prompt offers only the two derived categories")
        expect(prompt.contains("I prefer async standups"),
               "the prompt carries the verbatim transcript line")
        expect(prompt.contains("[1] en-US"), "the prompt numbers the lines from 1")
        expect(!prompt.contains("category: manual") && !prompt.contains("manual;"),
               "the prompt never offers the founder-authored manual category")

        let chinesePrompt = MeetingSummarizer.factsPrompt(
            title: "Fixture",
            segments: segments,
            language: .chinese
        )
        expect(chinesePrompt.contains("sourceNumber"), "the Chinese facts prompt keeps the same field contract")
        expect(chinesePrompt.contains("最多 8 条"), "the Chinese facts prompt carries the same fact bound")

        // MARK: Exact-quote grounding

        let grounded = MemoryFactExtractor.verify(
            [candidate(
                "I prefer async standups, daily calls eat my morning.",
                sourceNumber: 1,
                quote: "I prefer async standups, daily calls eat my morning."
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(grounded.issue == nil, "a fact quoted exactly from a cited line is accepted")
        expect(grounded.facts.count == 1, "one accepted fact is reported once")
        expect(grounded.rejectedCount == 0, "nothing is rejected when the quote is exact")

        let fact = grounded.facts[0]
        expect(fact.state == .suggested,
               "extraction always produces a suggestion, never a confirmation")
        expect(fact.category == .interesting, "the model's derived category is kept")
        expect(fact.source?.kind == .meeting && fact.source?.recordID == meetingID,
               "a fact keeps the meeting it was read from as provenance")
        expect(fact.source?.segmentID == segments[0].id,
               "a fact cites the exact stable segment id it quoted")
        expect(fact.evidence == "I prefer async standups, daily calls eat my morning.",
               "the stored evidence is the exact span found in the source line")
        expect(segments[0].text.contains(fact.evidence ?? ""),
               "the stored evidence is source text, not model text")
        expect(fact.createdAt == base && fact.updatedAt == base,
               "timestamps come from the caller's clock, not the fact layer")

        // The prompt's own example style: a standalone sentence whose first
        // word is capitalized by grammar. That capitalization alone is not a
        // name claim, so it must not reject a grounded fact.
        let thirdPerson = MemoryFactExtractor.verify(
            [candidate(
                "Prefers async standups, daily calls eat my morning.",
                sourceNumber: 1,
                quote: "I prefer async standups, daily calls eat my morning."
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(thirdPerson.facts.count == 1,
               "a one-sentence fact about the user is accepted when every content word is quoted")

        let importedName = MemoryFactExtractor.verify(
            [candidate(
                "Prefers async standups, daily calls eat morning with Maya.",
                sourceNumber: 1,
                quote: "I prefer async standups, daily calls eat my morning."
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(importedName.facts.isEmpty,
               "a name that is not in the quote is still refused inside a fact sentence")

        // An off-source claim: the quote exists nowhere in the cited line.
        let offSource = MemoryFactExtractor.verify(
            [candidate(
                "Prefers weekly one-on-ones.",
                sourceNumber: 2,
                quote: "I prefer weekly one-on-ones."
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(offSource.facts.isEmpty, "an unquoted fact is dropped")
        expect(offSource.issue == .rejected, "a reply with no verified fact reports rejection")
        expect(offSource.rejectionReasons.contains("quote not in cited line"),
               "the off-source quote is rejected for not being in the cited line")

        // A claim that imports a name the quote does not contain.
        let inventedName = MemoryFactExtractor.verify(
            [candidate(
                "Maya prefers async standups.",
                sourceNumber: 1,
                quote: "I prefer async standups"
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(inventedName.facts.isEmpty,
               "a fact that imports a name absent from its quote is dropped")

        // An in-range number on a noise line.
        let noise = MemoryFactExtractor.verify(
            [candidate("Mm-hmm.", sourceNumber: 3, quote: "Mm-hmm.")],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(noise.facts.isEmpty, "noise cannot support a memory fact")

        // Out-of-range source numbers are rejected, not clamped.
        let outOfRange = MemoryFactExtractor.verify(
            [candidate(
                "We ship on Thursdays.",
                sourceNumber: 9,
                quote: "We ship on Thursdays."
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(outOfRange.facts.isEmpty, "an out-of-range source number is rejected")
        expect(outOfRange.rejectionReasons.contains("source out of range"),
               "the out-of-range citation is reported")

        // MARK: Category enforcement

        let systemFact = MemoryFactExtractor.verify(
            [candidate(
                "We ship on Thursdays.",
                sourceNumber: 2,
                quote: "We ship on Thursdays.",
                category: .system
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(systemFact.facts.count == 1 && systemFact.facts[0].category == .system,
               "the system category is accepted and kept")

        let manualClaim = MemoryFactExtractor.verify(
            [candidate(
                "Runs the Singapore office.",
                sourceNumber: 1,
                quote: "I prefer async standups",
                category: .manual
            )],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(manualClaim.facts.isEmpty,
               "a model reply can never author a founder-authored manual fact")
        expect(manualClaim.rejectionReasons.contains("manual category is founder-authored"),
               "the manual-category rejection is reported honestly")

        // MARK: Bounds

        let manyText = (0..<10)
            .map { "[\($0 * 4)s] I use tool\($0) for design review." }
            .joined(separator: "\n")
        let manyMeeting = meeting(manyText)
        let many = MemoryFactExtractor.verify(
            (0..<10).map { index in
                candidate(
                    "I use tool\(index) for design review.",
                    sourceNumber: index + 1,
                    quote: "I use tool\(index) for design review.",
                    category: .system
                )
            },
            segments: manyMeeting.segments,
            meetingID: meetingID,
            now: base
        )
        expect(many.facts.count == MemoryFactExtractor.maxFacts,
               "a fact pass is bounded to the declared maximum")
        expect(many.rejectedCount >= 2, "facts over the bound are counted as rejected")
        expect(many.rejectionReasons.contains("over fact limit"),
               "the over-limit drop is disclosed")

        let duplicate = MemoryFactExtractor.verify(
            [
                candidate(
                    "I prefer async standups, daily calls eat my morning.",
                    sourceNumber: 1,
                    quote: "I prefer async standups, daily calls eat my morning."
                ),
                candidate(
                    "i prefer async standups, daily calls eat my morning.",
                    sourceNumber: 1,
                    quote: "I prefer async standups, daily calls eat my morning."
                )
            ],
            segments: segments,
            meetingID: meetingID,
            now: base
        )
        expect(duplicate.facts.count == 1,
               "two claims on one cited line collapse to one fact")
        expect(duplicate.rejectionReasons.contains("duplicate"),
               "the collapsed duplicate is reported")

        // MARK: Planner integration (dedup + idempotency)

        let firstPlan = MemoryFactPlanner.plan(
            existing: [],
            incoming: grounded.facts + systemFact.facts,
            now: base
        )
        expect(firstPlan.insertions.count == 2,
               "distinct facts from one meeting are both inserted")
        expect(firstPlan.resultingFacts.allSatisfy { $0.state == .suggested },
               "derived facts enter the ledger as suggestions")
        expect(firstPlan.resultingFacts[0].source?.segmentID == segments[0].id,
               "a planned fact keeps its segment-level citation")

        let confirmed = firstPlan.resultingFacts[0].confirming(at: later)
        expect(confirmed?.state == .confirmed, "a suggested fact can be confirmed")
        var ledger = firstPlan.resultingFacts
        ledger[0] = confirmed ?? ledger[0]

        // Re-running extraction over the same transcript is idempotent and must
        // not downgrade the confirmation.
        let rerun = MemoryFactPlanner.plan(
            existing: ledger,
            incoming: grounded.facts + systemFact.facts,
            now: later
        )
        expect(rerun.insertions.isEmpty, "a re-run inserts nothing already known")
        expect(rerun.duplicates.count == 2, "both incoming claims are reported as already known")
        expect(rerun.resultingFacts[0].state == .confirmed && rerun.resultingFacts[0].id == ledger[0].id,
               "a re-run never downgrades or re-identifies a confirmation")
        expect(rerun.resultingFacts[0].text == ledger[0].text,
               "a re-run never rewrites the stored wording")

        // A same-sounding claim cited from a different meeting is a separate
        // fact: each is evidence for a different moment.
        var otherMeetingFacts = grounded.facts
        otherMeetingFacts[0].id = UUID()
        otherMeetingFacts[0].source = MemoryFactSource(
            kind: .meeting,
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000F2")!,
            segmentID: "en-US:0"
        )
        let crossMeeting = MemoryFactPlanner.plan(
            existing: ledger,
            incoming: otherMeetingFacts,
            now: later
        )
        expect(crossMeeting.insertions.count == 1,
               "the same claim cited from another meeting stays a separate fact")

        // MARK: Review transitions

        var review = MemoryFactPlanner.plan(existing: [], incoming: grounded.facts, now: base)
            .resultingFacts[0]
        expect(review.confirming(at: later)?.state == .confirmed,
               "confirm moves a suggestion to confirmed")
        review = review.confirming(at: later) ?? review
        expect(review.updatedAt == later, "confirming stamps the review time")
        expect(review.confirming(at: later) == nil, "confirming an already confirmed fact is a no-op")
        expect(review.rejecting(at: later)?.state == .rejected,
               "reject keeps the fact and its provenance")
        review = review.rejecting(at: later) ?? review
        expect(review.source == grounded.facts[0].source,
               "rejecting never drops the citation")
        expect(review.reopening(at: later)?.state == .suggested,
               "a rejected fact can be reopened for review")
        review = review.reopening(at: later) ?? review
        expect(review.reopening(at: later) == nil, "reopening a suggested fact is a no-op")

        let editedDerived = review.editing(
            text: "Prefers synchronous standups.",
            category: .system,
            at: later
        )
        expect(editedDerived?.state == .suggested,
               "editing a derived fact sends it back for review")
        expect(editedDerived?.source == review.source,
               "editing a derived fact never moves its citation")
        expect(review.editing(text: review.text, category: review.category, at: later) == nil,
               "an unchanged edit is a no-op")

        let manual = MemoryFact.manual("Writes the weekly investor note.", now: base)
        expect(manual.state == .confirmed,
               "a founder-authored memory enters confirmed")
        expect(manual.editing(
            text: "Writes the monthly investor note.",
            category: .manual,
            at: later
        )?.state == .confirmed,
               "editing a founder-authored memory stays confirmed")
        expect(manual.evidence == nil,
               "a founder-authored memory has no invented evidence")

        let deleted = MemoryFactPlanner.deleting(ledger[0].id, from: ledger)
        expect(deleted.count == ledger.count - 1, "delete removes the fact row")
        expect(MemoryFactPlanner.deleting(UUID(), from: ledger).count == ledger.count,
               "deleting an unknown fact changes nothing")
        expect(MemoryFactPlanner.visible([review, review.confirming(at: later) ?? review]).count == 2,
               "the visible list keeps suggested and confirmed facts")
        expect(MemoryFactPlanner.visible([review.rejecting(at: later) ?? review]).isEmpty,
               "a rejected fact is hidden until reopened")

        // MARK: Staleness after a correction

        var staleFact = grounded.facts[0]
        staleFact.source = MemoryFactSource(kind: .meeting, id: meetingID, segmentID: "en-US:0")
        staleFact.evidence = "I prefer async standups, daily calls eat my morning."
        expect(!stored.isStaleMemoryFact(staleFact),
               "a fact whose cited line still carries its evidence is not stale")

        let corrected = meeting(
            "[0s] I prefer synchronous standups, daily calls eat my morning.\n"
                + "[4s] We ship on Thursdays.",
            id: meetingID
        )
        expect(corrected.isStaleMemoryFact(staleFact),
               "a corrected cited line marks the fact stale instead of pretending it holds")

        let removedLine = meeting("[4s] We ship on Thursdays.", id: meetingID)
        expect(removedLine.isStaleMemoryFact(staleFact),
               "a missing cited line marks the fact stale")

        // MARK: Storage compatibility

        let encoded = try! JSONEncoder().encode(staleFact)
        let decodedFact = try? JSONDecoder().decode(MemoryFact.self, from: encoded)
        expect(decodedFact == staleFact,
               "a fact with evidence round-trips through JSON")

        // A fact saved by Build 22 has no `evidence` key. Optional decoding
        // must leave it nil, which is what keeps an existing library loadable.
        let legacy = """
        {"id":"00000000-0000-0000-0000-0000000000AA","category":"interesting",\
        "text":"Prefers async standups.","state":"confirmed",\
        "createdAt":0,"updatedAt":0}
        """.data(using: .utf8)!
        let decodedLegacy = try? JSONDecoder().decode(MemoryFact.self, from: legacy)
        expect(decodedLegacy != nil, "a fact stored before the evidence field still decodes")
        expect(decodedLegacy?.evidence == nil, "the missing evidence field decodes as nil")
        expect(decodedLegacy?.source == nil, "a legacy manual fact keeps its nil source")

        finish(checks: checks, failures: failures)
    }

    private static func finish(checks: Int, failures: [String]) -> Never {
        for failure in failures { print("FAIL: \(failure)") }
        print("Fact checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Facts prompt contract, exact-quote grounding, provenance, category enforcement, bounds, planner idempotency, review transitions, staleness, and decode tolerance are intact.")
            exit(0)
        }
        exit(1)
        fatalError("unreachable")
    }
}
