import Foundation

// Standalone regression harness for the Build 25 extractive integration:
// LexicalEmbedder (the deterministic `SentenceEmbedder` seam) and the
// spotted-commitment → `ProposedActionItem` mapping that makes action items
// work without a model.
//
// Foundation-only on purpose. Nothing here touches SwiftUI, SpeechProbe
// storage, or the model; UI persistence is covered by the app build, not by a
// harness. Covered:
//   - LexicalEmbedder determinism, fixed width, L2 normalization, cosine
//     symmetry, case/punctuation/word-order invariance, empty text, CJK bigram
//     similarity, and the in-file self-check it ships;
//   - every mapped item's text/evidence is a verbatim stored line, the owner is
//     the spotter's grounded label or nil (never an invented person), the due
//     span is on the cited line or nil, and the assignment follows
//     `ActionItemTriage.classify`;
//   - decisions are not action items by default;
//   - the deterministic/model merge drops the same sentence but keeps a second
//     distinct commitment on the same line;
//   - the item cap;
//   - `MeetingRecord.keyPoints` decoding: absent → nil (legacy store), present
//     → equal bullets, and each bullet cites a real segment.
//
// Compile on a Mac with Xcode 27 (Foundation + NaturalLanguage only; the same
// file list check-facts uses plus the three extractive files):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/LexicalEmbedder.swift \
//     prototype/check-extractive-integration.swift \
//     -o /tmp/hootz-check-extractive
//   /tmp/hootz-check-extractive

@main
struct CheckExtractiveIntegration {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        // MARK: LexicalEmbedder

        for failure in LexicalEmbedder.selfCheck() {
            expect(false, "self-check: \(failure)")
        }

        let embedder = LexicalEmbedder(dimension: 1024)
        let text = "Send the investor deck by Friday."
        let vector = embedder.embed(text)
        expect(vector.count == 1024, "embedding width should be the requested dimension")
        expect(vector == embedder.embed(text), "embedding should be deterministic")
        let magnitude = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        expect(abs(magnitude - 1) < 0.0001, "embedding should be L2-normalized")
        expect(LexicalEmbedder.cosine(vector, vector) > 0.999, "self cosine should be ~1")
        expect(
            abs(LexicalEmbedder.cosine(vector, embedder.embed("Deck investor Friday the send by.")) - 1) < 0.0001,
            "bag of words should ignore word order"
        )
        let empty = embedder.embed("")
        expect(empty.allSatisfy { $0 == 0 }, "empty text should embed as a zero vector")
        expect(LexicalEmbedder.cosine(vector, empty) == 0, "a zero vector should have cosine 0")
        expect(
            LexicalEmbedder.cosine(vector, embedder.embed("The rooftop garden needs drainage.")) < 0.35,
            "unrelated text should not be similar"
        )
        let mandarinVector = embedder.embed("明天开会讨论预算")
        let nearMandarin = embedder.embed("明天开会讨论预算和排期")
        let farMandarin = embedder.embed("屋顶花园需要新的排水")
        expect(
            LexicalEmbedder.cosine(mandarinVector, nearMandarin)
                > LexicalEmbedder.cosine(mandarinVector, farMandarin),
            "shared CJK surface should score higher"
        )
        expect(
            LexicalEmbedder.features(in: "明天开会").count == 3,
            "a four-character Han run should produce three bigrams"
        )

        // MARK: Spotter fixtures

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let reference = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 15, hour: 9)
        )!

        func segment(
            _ text: String,
            locale: String,
            line: Int,
            start: Double,
            ordinal: Int? = nil,
            name: String? = nil,
            isSelf: Bool = false
        ) -> TranscriptSegment {
            TranscriptSegment(
                id: "\(locale):\(line)",
                locale: locale,
                lineIndex: line,
                text: text,
                timestamp: "\(start)s",
                timing: SegmentTiming(start: start, end: nil),
                speakerTurnID: ordinal.map { "speaker\($0):\(locale):\(line)" },
                speakerLabel: ordinal.map { "Speaker \($0)" },
                speakerOrdinal: ordinal,
                speakerName: name,
                speakerIsSelf: isSelf
            )
        }

        let firstPerson = segment(
            "I'll send the investor deck by Friday.",
            locale: "en-US", line: 0, start: 0, ordinal: 1, name: "Maya"
        )
        let delegation = segment(
            "Can you review the pricing page before the launch?",
            locale: "en-US", line: 1, start: 5
        )
        let unattributedFirstPerson = segment(
            "I'll take care of the venue by Monday.",
            locale: "en-US", line: 2, start: 10
        )
        let decision = segment(
            "We decided to go with vendor B.",
            locale: "en-US", line: 3, start: 15, ordinal: 1, name: "Maya"
        )
        let mandarin = segment(
            "明天你来改一下这个方案。",
            locale: "zh-CN", line: 0, start: 20
        )
        let segments = [firstPerson, delegation, unattributedFirstPerson, decision, mandarin]

        let spotted = CommitmentSpotter.spot(
            in: segments,
            referenceDate: reference,
            calendar: calendar
        )
        let spottedTypes: [SpottedCommitmentType] = spotted.map { $0.type }
        expect(
            spottedTypes == [.action, .action, .action, .decision, .action],
            "spotter should find four actions and one decision, in order"
        )

        // MARK: Mapping rules

        let items = SpottedActionItemPlanner.items(from: spotted)
        expect(items.count == 4, "decisions should not become action items by default")
        expect(
            SpottedActionItemPlanner.items(from: spotted, includeDecisions: true).count == 5,
            "includeDecisions should expose the decision for diagnostics"
        )

        guard items.count == 4 else {
            report(checks: checks, failures: failures)
            return
        }

        let deck = items[0]
        expect(deck.text == "I'll send the investor deck by Friday.", "text should be verbatim")
        expect(deck.evidence == firstPerson.text, "evidence should be the exact source line")
        expect(deck.sourceID == firstPerson.id, "sourceID should be the cited segment")
        expect(deck.sourceText == firstPerson.text, "sourceText should be the verbatim line")
        expect(deck.owner == "Maya", "a first-person promise should take the stored speaker name")
        expect(
            deck.due?.lowercased().contains("friday") == true,
            "the due span should be the grounded date text"
        )
        expect(!deck.confirmed, "a spotted item should be an unconfirmed suggestion")
        expect(
            deck.assignment == ActionItemAssignment.others,
            "a named other speaker should classify as theirs"
        )

        let review = items[1]
        expect(review.text == "Can you review the pricing page before the launch?", "delegation text should be verbatim")
        expect(review.owner == nil, "a delegation with no detected name must not invent an owner")
        expect(
            review.assignment == ActionItemAssignment.needsReview,
            "an unowned delegation should need review"
        )

        let venue = items[2]
        expect(
            venue.owner == nil,
            "a first-person promise on an unattributed line must not invent an owner"
        )
        expect(
            venue.due?.lowercased().contains("monday") == true,
            "an English due span should stay grounded"
        )

        let chinese = items[3]
        expect(chinese.text == "明天你来改一下这个方案。", "Mandarin text should be verbatim")
        expect(chinese.owner == nil, "明天 is a time word, never an owner")
        expect(chinese.due == "明天", "the Mandarin relative date span should be grounded")

        // No item may carry an owner or due that is not evidence.
        for item in items {
            if let owner = item.owner {
                var groundedByTurn = false
                for candidate in segments where candidate.id == item.sourceID {
                    let nameMatches: Bool = candidate.speakerName == owner
                    let labelMatches: Bool = candidate.speakerLabel == owner
                    let selfMatches: Bool = candidate.speakerIsSelf && owner == "Me"
                    if nameMatches || labelMatches || selfMatches {
                        groundedByTurn = true
                    }
                }
                expect(
                    groundedByTurn || item.sourceText.contains(owner),
                    "owner \(owner) is not grounded in the citation"
                )
            }
            if let due = item.due {
                expect(
                    item.sourceText.lowercased().contains(due.lowercased()),
                    "due \(due) is not a span of the cited line"
                )
            }
        }

        // A named founder turn should classify as mine only through the
        // founder's own marker, never by default.
        let mine: [ProposedActionItem] = SpottedActionItemPlanner.items(
            from: spotted,
            meMarkers: ["maya"]
        )
        expect(
            mine[0].assignment == ActionItemAssignment.mine,
            "the founder's own marker should classify as mine"
        )

        // A turn the founder marked "This is me" owns its promise even when its
        // label is still the anonymous "Speaker N".
        let selfTurn = segment(
            "I'll book the follow-up room.",
            locale: "en-US", line: 7, start: 40, ordinal: 1, isSelf: true
        )
        let selfItems: [ProposedActionItem] = SpottedActionItemPlanner.items(
            from: CommitmentSpotter.spot(in: [selfTurn])
        )
        expect(selfItems.count == 1, "a self-marked promise should map to one item")
        expect(selfItems.first?.owner == "Me", "a self-marked anonymous turn should read as Me")
        expect(
            selfItems.first?.assignment == ActionItemAssignment.mine,
            "a self-marked turn must never classify as theirs"
        )

        // MARK: Merge

        let duplicate = ProposedActionItem(
            id: UUID(),
            text: "Send the investor deck",
            evidence: "I'll send the investor deck by Friday.",
            sourceID: firstPerson.id,
            sourceText: firstPerson.text
        )
        let distinct = ProposedActionItem(
            id: UUID(),
            text: "Book the offsite catering",
            evidence: "Catering is still unbooked for the offsite.",
            sourceID: "en-US:9",
            sourceText: "Catering is still unbooked for the offsite."
        )
        let merged = SpottedActionItemPlanner.merge(
            deterministic: items,
            model: [duplicate, distinct]
        )
        expect(merged.count == 5, "the duplicate sentence should be dropped and the new one kept")
        expect(merged.contains { $0.sourceID == "en-US:9" }, "a distinct model item should survive")
        expect(
            merged.filter { $0.sourceID == firstPerson.id }.count == 1,
            "one cited sentence should never appear twice"
        )
        expect(
            merged.prefix(4).map { $0.sourceID } == items.map { $0.sourceID },
            "deterministic items keep precedence"
        )

        // MARK: Cap

        var many: [TranscriptSegment] = []
        for index in 0..<20 {
            many.append(
                segment(
                    "I'll finish item \(index) before the review.",
                    locale: "en-US", line: index, start: Double(index) * 10, ordinal: 2
                )
            )
        }
        let capped = SpottedActionItemPlanner.items(from: CommitmentSpotter.spot(in: many))
        expect(
            capped.count == SpottedActionItemPlanner.maximumItems,
            "the deterministic list should be bounded"
        )
        expect(
            capped.first?.sourceID == many.first?.id,
            "the bound should keep the earliest commitments"
        )

        // MARK: Persistence shape (Foundation only)

        var meeting = MeetingRecord(
            id: UUID(),
            title: "Investor sync",
            createdAt: Date(timeIntervalSince1970: 0),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US",
                    seconds: 30,
                    text: "[0s] I'll send the investor deck by Friday.\n[8s] Can you review the pricing page?"
                )
            ]
        )
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let legacy = try? decoder.decode(
            MeetingRecord.self,
            from: encoder.encode(meeting)
        )
        expect(legacy?.keyPoints == nil, "a record with no key points should round-trip as nil")
        let legacyJSON = (try? encoder.encode(meeting)).flatMap {
            String(data: $0, encoding: .utf8)
        }
        expect(
            legacyJSON?.contains("keyPoints") == false,
            "nil key points should encode no key at all"
        )

        let bullets = ExtractiveSummarizer.summarize(
            segments: meeting.segments,
            embed: LexicalEmbedder()
        ).bullets
        expect(!bullets.isEmpty, "a two-line meeting should produce key points")
        for bullet in bullets {
            expect(
                meeting.segments.contains { $0.id == bullet.id },
                "every key point should cite a real segment"
            )
            expect(
                meeting.segments.contains { $0.text.contains(bullet.text) },
                "every key point should be a verbatim slice of the transcript"
            )
        }
        meeting.keyPoints = bullets
        let roundTrip = try? decoder.decode(
            MeetingRecord.self,
            from: encoder.encode(meeting)
        )
        expect(roundTrip?.keyPoints == bullets, "key points should round-trip exactly")
        expect(roundTrip?.id == meeting.id, "the additive field should not disturb the rest of the record")

        report(checks: checks, failures: failures)
    }

    private static func report(checks: Int, failures: [String]) {
        if failures.isEmpty {
            print("check-extractive-integration: \(checks)/\(checks) passed")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            print("check-extractive-integration: \(checks - failures.count)/\(checks) passed")
            exit(1)
        }
    }
}
