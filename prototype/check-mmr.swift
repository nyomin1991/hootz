import Foundation

// Standalone regression harness for the deterministic MMR extractive
// summarizer in ExtractiveSummarizer.swift. No model is called and no app is
// built: every embedding here is either a hand-written table or a deterministic
// bag-of-words hash, so the checks pin the algorithm itself.
//
// Covered: same-speaker short-turn merging (and the ≥2 s / cross-speaker /
// unattributed non-merge cases), English + CJK filler filtering, first/last
// retention, all-filler short-meeting degradation, MMR redundancy suppression,
// chronological output, empty and short input, the bullet budget, speaker
// attribution (name → label → nil), untimed-line exclusion, non-finite/zero/
// ragged embedding tolerance, determinism, and a fixed hand-computed vector case
// whose MMR arithmetic is derived in the comments.
//
// Compile on a Mac with Xcode 27 (MeetingHistoryView.swift provides
// MeetingRecord/SpeakerTurn, MemoryModels.swift provides TranscriptSegment and
// TranscriptTiming):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/ExtractiveSummarizer.swift \
//     prototype/check-mmr.swift -o /tmp/chk-mmr
//   /tmp/chk-mmr

@main
struct CheckMMR {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        // MARK: Fixtures

        /// A timed segment; ordinal nil means "no diarizer attributed this line".
        func timed(
            _ text: String,
            line: Int,
            start: Double,
            end: Double? = nil,
            locale: String = "en-US",
            ordinal: Int? = nil,
            name: String? = nil
        ) -> TranscriptSegment {
            TranscriptSegment(
                id: "\(locale):\(line)",
                locale: locale,
                lineIndex: line,
                text: text,
                timestamp: "\(start)s",
                timing: SegmentTiming(start: start, end: end),
                speakerTurnID: ordinal.map { "speaker\($0):\(locale):\(line)" },
                speakerLabel: ordinal.map { "Speaker \($0)" },
                speakerOrdinal: ordinal,
                speakerName: name
            )
        }

        // Deterministic bag-of-words embedder: FNV-1a over each lowercased
        // token, counted into a fixed number of buckets. Same text and same
        // tokens always give the same vector; two texts with the same tokens
        // (ignoring case and punctuation) give the identical vector, which is
        // exactly the near-duplicate case MMR must suppress.
        struct HashEmbedder: SentenceEmbedder {
            let dimension: Int

            func embed(_ text: String) -> [Float] {
                var vector = [Float](repeating: 0, count: dimension)
                for token in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                    var hash: UInt64 = 14_695_981_039_346_656_037
                    for byte in token.utf8 {
                        hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
                    }
                    vector[Int(hash % UInt64(dimension))] += 1
                }
                return vector
            }
        }

        /// Exact-text lookup with a zero fallback; the hand-computed cases use
        /// it so the expected MMR result depends only on the arithmetic below.
        struct TableEmbedder: SentenceEmbedder {
            let table: [String: [Float]]

            func embed(_ text: String) -> [Float] {
                table[text] ?? [0]
            }
        }

        let hash = HashEmbedder(dimension: 64)

        // MARK: Short-turn merging

        let mergeSegments = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("The mobile client will keep using it.", line: 1, start: 3.5, end: 6, ordinal: 1),
            timed("Maya will send the demo by Friday.", line: 2, start: 12, end: 14, ordinal: 2, name: "Maya Chen"),
            timed("The export button was removed today.", line: 3, start: 14.5, end: 16, ordinal: 2, name: "Maya Chen"),
            timed("Let's review the plan next week.", line: 4, start: 20, end: 22, ordinal: 2, name: "Maya Chen")
        ]
        let mergeCandidates = ExtractiveSummarizer.candidateUnits(from: mergeSegments)
        expect(mergeCandidates.count == 3,
               "0.5 s gap between two turns of the same speaker merges; the 4 s gap does not")
        expect(mergeCandidates[0].segmentIDs == ["en-US:0", "en-US:1"],
               "a merged sentence keeps every contributing segment id, in order")
        expect(mergeCandidates[0].text
            == "We decided to keep the public API. The mobile client will keep using it.",
               "merged text is the verbatim parts joined by one space")
        expect(mergeCandidates[0].startSeconds == 0 && mergeCandidates[0].endSeconds == 6,
               "a merged sentence spans from the first start to the last end")
        expect(mergeCandidates[0].speakerLabel == "Speaker 1",
               "an anonymous turn keeps its label")
        expect(mergeCandidates[1].speakerLabel == "Maya Chen",
               "a founder-confirmed name wins over the anonymous label")
        expect(mergeCandidates[2].segmentIDs == ["en-US:4"],
               "a 4 s silence starts a new sentence")

        let mergeSummary = ExtractiveSummarizer.summarize(segments: mergeSegments, embed: hash)
        expect(mergeSummary.bullets.count == 3 && mergeSummary.candidateCount == 3,
               "fewer candidates than the budget selects them all")
        expect(mergeSummary.bullets.allSatisfy { $0.segmentIDs.count <= 2 },
               "no bullet invents a source line")
        expect(mergeSummary.bullets.first?.text == mergeCandidates[0].text,
               "the merged sentence is the bullet text, not a rewrite")

        // Exactly 2.0 s is not "less than 2.0 s".
        let boundarySegments = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("The mobile client will keep using it.", line: 1, start: 5, end: 7, ordinal: 1)
        ]
        expect(ExtractiveSummarizer.candidateUnits(from: boundarySegments).count == 2,
               "a 2.0 s silence is the documented boundary and does not merge")

        // Different speakers never merge, however close they speak.
        let crossSpeaker = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("The mobile client will keep using it.", line: 1, start: 3.2, end: 6, ordinal: 2)
        ]
        expect(ExtractiveSummarizer.candidateUnits(from: crossSpeaker).count == 2,
               "two speakers 0.2 s apart stay two sentences")

        // Unattributed lines are not one speaker.
        let unattributed = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3),
            timed("The mobile client will keep using it.", line: 1, start: 3.2, end: 6)
        ]
        expect(ExtractiveSummarizer.candidateUnits(from: unattributed).count == 2,
               "unattributed neighbours never merge on a nil identity")

        // Different recognition passes stay separate even when the gap is small.
        let bilingual = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("我们决定保留这个接口，下周继续讨论。", line: 1, start: 3.2, end: 6,
                  locale: "zh-CN", ordinal: 1)
        ]
        expect(ExtractiveSummarizer.candidateUnits(from: bilingual).count == 2,
               "the same speaker in two passes stays two sentences")

        // MARK: Filler filtering

        let fillerSegments = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("Okay.", line: 1, start: 5, end: 6, ordinal: 2),
            timed("Maya will send the demo by Friday.", line: 2, start: 8, end: 11, ordinal: 1),
            timed("Yeah, makes sense.", line: 3, start: 13, end: 15, ordinal: 2),
            timed("The export button was removed today.", line: 4, start: 17, end: 20, ordinal: 1)
        ]
        let fillerCandidates = ExtractiveSummarizer.candidateUnits(from: fillerSegments)
        expect(fillerCandidates.count == 3,
               "two backchannels under five words are dropped")
        expect(!fillerCandidates.contains { $0.text == "Yeah, makes sense." },
               "the founder's filler example is not a candidate")
        expect(ExtractiveSummarizer.isFiller("Yeah, makes sense."),
               "three words is filler")
        expect(!ExtractiveSummarizer.isFiller("We decided to keep the public API."),
               "seven words is not filler")
        expect(ExtractiveSummarizer.isFiller("好的。"),
               "two Han characters is filler")
        expect(!ExtractiveSummarizer.isFiller("我们决定保留这个接口，下周继续讨论。"),
               "sixteen Han characters is not filler")
        expect(ExtractiveSummarizer.isFiller("..."),
               "punctuation-only text has no content words")

        // An all-filler meeting still summarizes: a thin summary beats nothing.
        let allFiller = [
            timed("Yeah, makes sense.", line: 0, start: 0, ordinal: 1),
            timed("Okay sure.", line: 1, start: 1, ordinal: 2)
        ]
        let allFillerSummary = ExtractiveSummarizer.summarize(segments: allFiller, embed: hash)
        expect(allFillerSummary.candidateCount == 2,
               "never drop every segment a short meeting has")
        expect(allFillerSummary.bullets.count == 2,
               "the all-filler fallback still produces bullets")

        // MARK: First / last retention

        let edgeSegments = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("Okay.", line: 1, start: 4, ordinal: 2),
            timed("Yeah, makes sense.", line: 2, start: 5, ordinal: 1),
            timed("The export button was removed today.", line: 3, start: 7, end: 10, ordinal: 2)
        ]
        let edgeCandidates = ExtractiveSummarizer.candidateUnits(from: edgeSegments)
        expect(edgeCandidates.first?.segmentIDs == ["en-US:0"],
               "the first substantive sentence is kept")
        expect(edgeCandidates.last?.segmentIDs == ["en-US:3"],
               "the last substantive sentence is kept")
        let edgeSummary = ExtractiveSummarizer.summarize(segments: edgeSegments, embed: hash)
        expect(edgeSummary.bullets.map(\.id) == ["en-US:0", "en-US:3"],
               "opening and closing sentences survive to the summary")

        // MARK: MMR redundancy

        // The two Fridays are token-identical, so HashEmbedder gives them the
        // same vector. With A duplicated, the centroid points halfway between
        // A and B: sim(A,q)=sim(B,q)=1/√2, sim(C,A)=1.
        //   iter 1: A (0.6·0.7071 = 0.4243, tie with C, earlier wins)
        //   iter 2: B (0.6·0.7071 − 0) = 0.4243
        //           C (0.6·0.7071 − 0.4·1) = 0.0243  → B
        // So the duplicate is suppressed and the distinct line is taken.
        let duplicateSegments = [
            timed("Maya will send the demo by Friday.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("The export button was removed today.", line: 1, start: 5, end: 8, ordinal: 2),
            timed("Maya will send the demo by Friday", line: 2, start: 10, end: 13, ordinal: 1)
        ]
        let diverseSummary = ExtractiveSummarizer.summarize(
            segments: duplicateSegments, embed: hash, lambda: 0.6, maxBullets: 2
        )
        expect(diverseSummary.bullets.map(\.id) == ["en-US:0", "en-US:1"],
               "MMR takes one of two near-duplicate sentences, then the distinct one")
        expect(diverseSummary.selectedCount == 2 && diverseSummary.candidateCount == 3,
               "the suppressed duplicate is still counted as a candidate")
        expect(diverseSummary.isTruncated, "a 2-of-3 selection reports truncation")

        // MARK: Chronological output

        // A hand-computed case where MMR selects the LAST sentence first.
        //   P=(1,0)  Q=(0,1)  R=(0.2,0.98)
        //   q = normalize((1.2, 1.98)/3) = (0.5183, 0.8552)
        //   sims: P 0.5183, Q 0.8552, R 0.9416
        //   iter 1 → R; iter 2 → P (0.2310) beats Q (0.1212)
        // Selection order is R, P; output order must be P (0 s), R (8 s).
        let orderedTexts = [
            "We decided to keep the public API.",
            "The export button was removed today.",
            "Maya will send the demo by Friday."
        ]
        let orderedTable: [String: [Float]] = [
            orderedTexts[0]: [1, 0],
            orderedTexts[1]: [0, 1],
            orderedTexts[2]: [0.2, 0.98]
        ]
        expect(orderedTexts.allSatisfy { orderedTable[$0] != nil },
               "every chronological fixture has a hand-assigned vector")
        let orderedSegments = [
            timed(orderedTexts[0], line: 0, start: 0, end: 3, ordinal: 1),
            timed(orderedTexts[1], line: 1, start: 4, end: 7, ordinal: 2),
            timed(orderedTexts[2], line: 2, start: 8, end: 11, ordinal: 1)
        ]
        let orderedSummary = ExtractiveSummarizer.summarize(
            segments: orderedSegments, embed: TableEmbedder(table: orderedTable),
            lambda: 0.6, maxBullets: 2
        )
        expect(orderedSummary.bullets.map(\.id) == ["en-US:0", "en-US:2"],
               "bullets come back chronologically, not in selection order")
        expect(orderedSummary.bullets.map(\.startSeconds) == [0, 8],
               "chronological order is by parsed start time")
        expect(orderedSummary.bullets.map(\.clockStamp) == ["0:00", "0:08"],
               "each bullet exposes a grounded display stamp")

        // MARK: Fixed hand-computed case

        //   A=(1,0) at 0 s, B=(0,1) at 4 s, C=(1,0) at 8 s.
        //   centroid = ((1+0+1)/3, (0+1+0)/3) = (0.6667, 0.3333)
        //   normalized q = (0.8944, 0.4472)
        //   sims: A 0.8944, B 0.4472, C 0.8944
        //   λ=0.6, iter 1: A (0.5367; tie with C, earlier index wins)
        //   iter 2: B 0.6·0.4472 = 0.2683
        //           C 0.6·0.8944 − 0.4·sim(C,A)=0.5367−0.4 = 0.1367 → B
        //   λ=1.0, iter 2: C (0.8944) beats B (0.4472) — relevance-only keeps
        //   the duplicate, which is why the shipped λ is 0.6.
        let handTexts = [
            "We decided to keep the public API.",
            "The export button was removed today.",
            "Maya will send the demo by Friday."
        ]
        let handTable: [String: [Float]] = [
            handTexts[0]: [1, 0],
            handTexts[1]: [0, 1],
            handTexts[2]: [1, 0]
        ]
        let handSegments = [
            timed(handTexts[0], line: 0, start: 0, end: 3, ordinal: 1),
            timed(handTexts[1], line: 1, start: 4, end: 7, ordinal: 2),
            timed(handTexts[2], line: 2, start: 8, end: 11, ordinal: 1)
        ]
        let handSummary = ExtractiveSummarizer.summarize(
            segments: handSegments, embed: TableEmbedder(table: handTable),
            lambda: 0.6, maxBullets: 2
        )
        expect(handSummary.bullets.map(\.id) == ["en-US:0", "en-US:1"],
               "hand-computed MMR picks A, then B over the duplicate C")
        expect(handSummary.candidateCount == 3 && handSummary.selectedCount == 2,
               "the hand-computed case reports 3 candidates and 2 bullets")
        expect(abs(handSummary.lambda - 0.6) < 0.0001,
               "the summary echoes the λ it used")

        let relevanceOnly = ExtractiveSummarizer.summarize(
            segments: handSegments, embed: TableEmbedder(table: handTable),
            lambda: 1, maxBullets: 2
        )
        expect(relevanceOnly.bullets.map(\.id) == ["en-US:0", "en-US:2"],
               "λ=1 keeps the near-duplicate, confirming diversity comes from MMR")
        expect(abs(relevanceOnly.lambda - 1) < 0.0001,
               "λ=1 is echoed unchanged")

        // The centroid is the whole-candidate average, so the first pick on a
        // tie is the earliest sentence (no dictionary order leaks in).
        let tieSummary = ExtractiveSummarizer.summarize(
            segments: handSegments, embed: TableEmbedder(table: handTable),
            lambda: 0.6, maxBullets: 1
        )
        expect(tieSummary.bullets.map(\.id) == ["en-US:0"],
               "a relevance tie breaks chronologically")

        // MARK: Empty and short input

        let emptySummary = ExtractiveSummarizer.summarize(segments: [], embed: hash)
        expect(emptySummary.bullets.isEmpty && emptySummary.candidateCount == 0,
               "no segments yields an empty summary with zero candidates")
        expect(emptySummary.selectedCount == 0 && emptySummary.isEmpty,
               "an empty summary reports zero selected bullets")
        expect(emptySummary.lambda == ExtractiveSummarizer.defaultLambda,
               "the default λ is reported for an empty input")

        // An untimed line cannot be a bullet: a bullet promises a stamp.
        let untimedOnly = [
            TranscriptSegment(id: "en-US:0", locale: "en-US", lineIndex: 0,
                              text: "We decided to keep the public API.", timestamp: nil),
            TranscriptSegment(id: "en-US:1", locale: "en-US", lineIndex: 1,
                              text: "Maya will send the demo by Friday.",
                              timestamp: "not-a-stamp", timing: nil)
        ]
        expect(ExtractiveSummarizer.summarize(segments: untimedOnly, embed: hash).isEmpty,
               "segments without a parseable start time are not summarized")

        let whitespace = [
            timed("   ", line: 0, start: 0, ordinal: 1),
            timed("We decided to keep the public API.", line: 1, start: 2, ordinal: 1)
        ]
        expect(ExtractiveSummarizer.candidateUnits(from: whitespace).count == 1,
               "an empty-text line is not a sentence")

        let shortSegments = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3, ordinal: 1),
            timed("Maya will send the demo by Friday.", line: 1, start: 5, end: 8, ordinal: 2)
        ]
        let shortSummary = ExtractiveSummarizer.summarize(segments: shortSegments, embed: hash)
        expect(shortSummary.bullets.count == 2 && shortSummary.candidateCount == 2,
               "a two-line meeting selects both lines")
        expect(!shortSummary.isTruncated,
               "a short meeting is not reported as truncated")
        expect(shortSummary.bullets.map(\.id) == ["en-US:0", "en-US:1"],
               "a short meeting keeps chronological order")

        // MARK: Budget

        let manyTexts = [
            "We decided to keep the public API.",
            "Maya will send the demo by Friday.",
            "The export button was removed today.",
            "The battery will last eight hours.",
            "Jen will update the pricing page.",
            "The supplier review moved to Monday.",
            "Sam will book the auditorium walkthrough.",
            "The onboarding copy needs one more pass.",
            "Derek will send the revised contract tomorrow.",
            "The launch date stays the same for now."
        ]
        let manySegments = manyTexts.enumerated().map { index, text in
            timed(text, line: index, start: Double(index) * 5, end: Double(index) * 5 + 2,
                  ordinal: (index % 2) + 1)
        }
        let budgetSummary = ExtractiveSummarizer.summarize(
            segments: manySegments, embed: hash, lambda: 0.6, maxBullets: 3
        )
        expect(budgetSummary.selectedCount == 3 && budgetSummary.candidateCount == 10,
               "the bullet budget is enforced")
        expect(budgetSummary.isTruncated, "a 3-of-10 summary reports truncation")
        expect(Set(budgetSummary.bullets.map(\.id)).count == 3,
               "no bullet is selected twice")
        expect(budgetSummary.bullets.map(\.startSeconds)
            == budgetSummary.bullets.map(\.startSeconds).sorted(),
               "a budgeted summary is still chronological")

        let defaultBudget = ExtractiveSummarizer.summarize(segments: manySegments, embed: hash)
        expect(defaultBudget.selectedCount == ExtractiveSummarizer.defaultMaxBullets,
               "the shipped budget is eight bullets")

        let zeroBudget = ExtractiveSummarizer.summarize(
            segments: manySegments, embed: hash, maxBullets: 0
        )
        expect(zeroBudget.bullets.isEmpty && zeroBudget.candidateCount == 10,
               "a zero budget selects nothing but still counts candidates")

        // MARK: Speaker attribution

        let attribution = [
            timed("We decided to keep the public API.", line: 0, start: 0, end: 3,
                  ordinal: 1, name: "Maya Chen"),
            timed("The mobile client will keep using it.", line: 1, start: 5, end: 8, ordinal: 2),
            timed("The export button was removed today.", line: 2, start: 10, end: 13)
        ]
        let attributionSummary = ExtractiveSummarizer.summarize(segments: attribution, embed: hash)
        expect(attributionSummary.bullets.first?.speakerLabel == "Maya Chen",
               "a confirmed name is the bullet's speaker label")
        expect(attributionSummary.bullets.first?.speakerOrdinal == 1,
               "the speaker ordinal is carried for a later name attach")
        expect(attributionSummary.bullets[1].speakerLabel == "Speaker 2",
               "an anonymous turn keeps its label")
        expect(attributionSummary.bullets[2].speakerLabel == nil
            && attributionSummary.bullets[2].speakerOrdinal == nil,
               "an unattributed line stays nil, never a default speaker")

        // MARK: Embedding tolerance and determinism

        // Zero, non-finite, and ragged vectors must not crash or produce NaN;
        // every tie then falls back to chronology.
        struct AwkwardEmbedder: SentenceEmbedder {
            func embed(_ text: String) -> [Float] {
                if text.contains("API") { return [0, 0, 0] }
                if text.contains("export") { return [.nan, .infinity, 1] }
                return [1]
            }
        }
        let awkward = ExtractiveSummarizer.summarize(
            segments: manySegments, embed: AwkwardEmbedder(), maxBullets: 2
        )
        expect(awkward.selectedCount == 2,
               "zero, non-finite and ragged vectors still select bullets")
        expect(awkward.bullets.allSatisfy { $0.startSeconds.isFinite },
               "degenerate embeddings do not corrupt a bullet's timing")

        let emptyVectors = ExtractiveSummarizer.summarize(
            segments: shortSegments,
            embed: TableEmbedder(table: [:]), // every vector is [0]
            maxBullets: 2
        )
        expect(emptyVectors.bullets.map(\.id) == ["en-US:0", "en-US:1"],
               "zero embeddings fall back to chronological order")

        let firstPass = ExtractiveSummarizer.summarize(segments: manySegments, embed: hash)
        let secondPass = ExtractiveSummarizer.summarize(segments: manySegments, embed: hash)
        expect(firstPass == secondPass,
               "the same segments and embeddings always produce the same summary")
        expect(firstPass.bullets.map(\.id) == firstPass.bullets.map(\.id).sorted(),
               "default output is chronological")

        // Timing may be nil on a line's `end`; merging must not need it.
        let startOnly = [
            timed("We decided to keep the public API.", line: 0, start: 0, ordinal: 1),
            timed("The mobile client will keep using it.", line: 1, start: 1.5, ordinal: 1)
        ]
        expect(ExtractiveSummarizer.candidateUnits(from: startOnly).count == 1,
               "a missing end falls back to the previous start for the gap")

        finish(checks: checks, failures: failures)
    }

    private static func finish(checks: Int, failures: [String]) -> Never {
        for failure in failures { print("FAIL: \(failure)") }
        print("MMR extractive checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Short-turn merging, filler filtering, first/last retention, MMR diversity, chronological output, graceful degradation, speaker attribution and embedding tolerance are intact.")
            exit(0)
        }
        exit(1)
    }
}
