import Foundation

// Standalone regression harness for the MiniLM / lexical embedding seam, plus
// the mean-pooling arithmetic that ships.
//
// Foundation-only and *no model download*: the interesting parts of
// `MiniLMEmbedder.swift` were factored so they can be checked here on any Mac —
// the fallback decision rule (`KeyPointEmbeddingDecision`), the pooling math
// (`MiniLMMath`), the synchronous bridge (`PrecomputedSentenceEmbedder`) and the
// coordinator's all-or-nothing behaviour. Whether the 471 MB bundle itself
// embeds well is not host-testable without fetching weights; the harness says so
// and asserts the model-only invariants (384 dims, unit length, cross-lingual
// similarity) only when a snapshot happens to be present.
//
// Compile on a Mac with Xcode 27 (same file list the extractive harness uses,
// plus MiniLMEmbedder.swift; `canImport(Embeddings)` is false here, so the
// embedder's stub branch compiles and the fallback is what we are testing):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/LexicalEmbedder.swift \
//     prototype/MiniLMEmbedder.swift prototype/check-minilm.swift \
//     -o /tmp/hootz-check-minilm
//   /tmp/hootz-check-minilm
//
// Covered:
//   - mean pooling over a hand-built 2×3 tensor, its normalization, unit
//     length, and the malformed-shape guards (no divide-by-zero, no crash);
//   - non-finite values are treated as 0 rather than poisoning the vector;
//   - the fallback decision table for every combination of "downloaded",
//     "load failed" and "has candidates";
//   - `plan(for:)` is consistent with `isModelDownloaded()` and is all-or-
//     nothing (one source for the whole summary);
//   - the lexical plan reproduces the deterministic lexical summary exactly,
//     and MMR/grounding are unchanged (bullets still cite real segments and
//     quote them verbatim);
//   - `PrecomputedSentenceEmbedder` returns the stored vector on a hit and `[]`
//     (not a fabricated vector) on a miss;
//   - when a snapshot *is* present, the real embedder returns 384-dim unit
//     vectors for English and 中文, and paraphrases score higher than an
//     unrelated sentence.

@main
struct CheckMiniLM {
    static func main() async {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        func close(_ value: Float, _ expected: Float, _ tolerance: Float = 0.0001) -> Bool {
            abs(value - expected) <= tolerance
        }

        // MARK: Model constants

        expect(MiniLMModel.embeddingDimension == 384, "MiniLM-L12 hidden size should be 384")
        expect(MiniLMModel.maxTokens == 128, "token budget should match the checkpoint's max_seq_length")
        expect(
            MiniLMModel.hubRepoID == "sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2",
            "the multilingual MiniLM repo id should be pinned exactly"
        )

        // MARK: Mean pooling arithmetic, 2 × 3 tensor
        //
        // rows [1,2,3] and [3,4,5] → mean [2,3,4] → /√29.

        let flat: [Float] = [1, 2, 3, 3, 4, 5]
        let mean = MiniLMMath.meanPool(flat: flat, tokenCount: 2)
        expect(mean == [2, 3, 4], "mean over 2 tokens of a 3-dim hidden should be [2,3,4]")

        let unit = MiniLMMath.normalize(mean)
        expect(unit.count == 3, "normalization must not change width")
        expect(close(unit[0], 0.37139068), "unit[0] should be 2/√29")
        expect(close(unit[1], 0.55708602), "unit[1] should be 3/√29")
        expect(close(unit[2], 0.74278135), "unit[2] should be 4/√29")

        let pooled = MiniLMMath.pooledEmbedding(flat: flat, tokenCount: 2)
        expect(pooled == unit, "pooledEmbedding should be mean-then-normalize")
        let magnitude = pooled.reduce(0) { $0 + $1 * $1 }.squareRoot()
        expect(close(magnitude, 1), "pooled embedding should be L2-normalized")

        // MARK: Pooling guards

        expect(
            MiniLMMath.meanPool(flat: [1, 2, 3, 4], tokenCount: 3).isEmpty,
            "a shape that does not divide evenly must yield [] (not a half vector)"
        )
        expect(MiniLMMath.meanPool(flat: [], tokenCount: 2).isEmpty, "empty tensor must yield []")
        expect(MiniLMMath.meanPool(flat: [1, 2], tokenCount: 0).isEmpty, "zero tokens must yield []")
        expect(
            MiniLMMath.normalize([0, 0, 0]) == [0, 0, 0],
            "a zero mean must survive normalization unchanged (no NaN)"
        )
        expect(
            MiniLMMath.pooledEmbedding(flat: [0, 0], tokenCount: 1) == [0, 0],
            "a pooled zero vector must stay zero, not become NaN"
        )

        // Non-finite values are sanitized, not propagated.
        let sanitized = MiniLMMath.meanPool(
            flat: [1, .nan, 3, .infinity, 4, 5],
            tokenCount: 2
        )
        expect(close(sanitized[0], 0.5), "NaN should count as 0 in the mean")
        expect(close(sanitized[1], 2), "an infinite value should count as 0 in the mean")
        expect(close(sanitized[2], 4), "finite values should still be averaged")

        // A 3-token, 1-dim sequence is the smallest complete pooling case.
        expect(
            MiniLMMath.meanPool(flat: [1, 2, 6], tokenCount: 3) == [3],
            "a 1-dim hidden layer should average to a scalar mean"
        )

        // MARK: Fallback decision table

        typealias Decision = KeyPointEmbeddingDecision
        expect(
            Decision.source(for: MiniLMPlanInput(modelDownloaded: false)) == .lexical,
            "no downloaded snapshot must fall back to lexical"
        )
        expect(
            Decision.source(for: MiniLMPlanInput(modelDownloaded: true)) == .miniLM,
            "a downloaded snapshot must be the primary (MiniLM) path"
        )
        expect(
            Decision.source(for: MiniLMPlanInput(modelDownloaded: true, modelLoadFailed: true)) == .lexical,
            "a load failure must fall back to lexical even when the snapshot exists"
        )
        expect(
            Decision.source(for: MiniLMPlanInput(modelDownloaded: true, hasCandidates: false)) == .lexical,
            "an empty candidate set must not touch the model"
        )
        expect(
            Decision.source(
                for: MiniLMPlanInput(modelDownloaded: false, modelLoadFailed: true, hasCandidates: false)
            ) == .lexical,
            "every failure mode lands on lexical"
        )

        // MARK: Precomputed bridge

        let bridge = PrecomputedSentenceEmbedder(vectors: ["a": [1, 0, 0]])
        expect(bridge.embed("a") == [1, 0, 0], "the bridge should return the stored vector")
        expect(bridge.embed("b").isEmpty, "a miss must return [] rather than an invented vector")
        expect(bridge.dimension == 384, "the bridge should report the model width")

        // MARK: Coordinator on this host

        let emptyPlan = await KeyPointEmbeddingCoordinator.plan(for: [])
        expect(emptyPlan.source == .lexical, "an empty candidate list must be lexical")

        let texts = [
            "We decided to send the investor deck by Friday.",
            "明天开会讨论预算。",
        ]
        let plan = await KeyPointEmbeddingCoordinator.plan(for: texts)
        let expectedSource: SentenceEmbeddingSource =
            MiniLMEmbedder.isModelDownloaded() ? .miniLM : .lexical
        expect(
            plan.source == expectedSource,
            "the plan source must agree with the on-disk snapshot state"
        )

        // MARK: MMR/grounding are unchanged by the seam

        func segment(
            _ text: String,
            locale: String,
            line: Int,
            start: Double,
            ordinal: Int? = nil,
            name: String? = nil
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
                speakerIsSelf: false
            )
        }

        let segments = [
            segment(
                "We decided to send the investor deck by Friday.",
                locale: "en-US", line: 0, start: 0, ordinal: 1, name: "Maya"
            ),
            segment("明天你来改一下这个方案。", locale: "zh-CN", line: 0, start: 5),
            segment(
                "The rooftop garden needs new drainage before winter.",
                locale: "en-US", line: 1, start: 12
            ),
        ]

        let lexicalDirect = ExtractiveSummarizer.summarize(
            segments: segments,
            embed: LexicalEmbedder()
        )
        let lexicalViaPlan = ExtractiveSummarizer.summarize(
            segments: segments,
            embed: KeyPointEmbeddingPlan.lexical().embedder
        )
        expect(
            lexicalDirect == lexicalViaPlan,
            "the lexical plan must reproduce the deterministic lexical summary exactly"
        )
        expect(!lexicalDirect.bullets.isEmpty, "the fixture should produce key points")

        let planned = ExtractiveSummarizer.summarize(
            segments: segments,
            embed: plan.embedder
        )
        expect(planned.bullets.count == lexicalDirect.bullets.count, "the plan must not change the budget")
        for bullet in planned.bullets {
            expect(
                segments.contains { $0.id == bullet.id },
                "every key point must still cite a real segment"
            )
            expect(
                segments.contains { $0.text.contains(bullet.text) },
                "every key point must still be a verbatim transcript slice"
            )
        }
        expect(planned.lambda == ExtractiveSummarizer.defaultLambda, "the seam must not change MMR's λ")

        // MARK: Model-only invariants (skipped without weights)

        if plan.source == .miniLM {
            do {
                try await MiniLMEmbedder.shared.load(allowDownload: false)
                let english = try await MiniLMEmbedder.shared.embed(
                    "We decided to send the investor deck by Friday."
                )
                let paraphrase = try await MiniLMEmbedder.shared.embed(
                    "We agreed to get the deck to investors before the weekend."
                )
                let chinese = try await MiniLMEmbedder.shared.embed("明天开会讨论预算。")
                let unrelated = try await MiniLMEmbedder.shared.embed(
                    "The rooftop garden needs new drainage."
                )

                for (name, vector) in [
                    ("english", english), ("paraphrase", paraphrase),
                    ("chinese", chinese), ("unrelated", unrelated),
                ] {
                    expect(
                        vector.count == MiniLMModel.embeddingDimension,
                        "\(name) embedding should be 384-dim"
                    )
                    let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
                    expect(close(norm, 1, 0.01), "\(name) embedding should be L2-normalized")
                    expect(vector.allSatisfy { $0.isFinite }, "\(name) embedding must be finite")
                }

                expect(
                    LexicalEmbedder.cosine(english, paraphrase) > LexicalEmbedder.cosine(english, unrelated),
                    "the model should score a paraphrase above an unrelated sentence"
                )
                expect(
                    LexicalEmbedder.cosine(english, chinese) > LexicalEmbedder.cosine(english, unrelated),
                    "cross-lingual similarity should beat an unrelated sentence"
                )
            } catch {
                expect(false, "a downloaded snapshot should load and embed: \(error)")
            }
        }

        report(checks: checks, failures: failures)
    }

    private static func report(checks: Int, failures: [String]) {
        if failures.isEmpty {
            print("check-minilm: \(checks)/\(checks) passed")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            print("check-minilm: \(checks - failures.count)/\(checks) passed")
            exit(1)
        }
    }
}
