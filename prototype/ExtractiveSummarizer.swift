import Foundation

// Deterministic, model-free MMR extractive summary for one meeting.
//
// Why extractive: the shipped summary path (MeetingSummary.swift) asks a 3B
// on-device model for claims and then *validates* every claim against the
// numbered transcript. That validation is what makes a generated summary safe,
// but it is also the expensive part — a model pass, a retry, and a per-claim
// grounding audit. An extractive summary removes the risk at the source: each
// bullet IS a source transcript sentence, so "faithful" is a construction
// property, not a claim to verify. A bullet can still be wrong about the
// meeting's significance (it is a ranking, not an interpretation), which is why
// every bullet keeps its segment id, stamp and speaker so the founder can jump
// straight back to the line.
//
// Why MMR: the naive alternative — take the longest or first N substantive
// lines — repeats one topic. Maximal Marginal Relevance (Carbonell & Goldstein,
// 1998) scores each remaining sentence as
//
//     λ·sim(sentence, query) − (1−λ)·max sim(sentence, already selected)
//
// so a sentence is rewarded for being about the meeting (the query is the
// centroid of every candidate) and penalised for saying what a chosen bullet
// already said. λ = 0.6 keeps the balance relevance-leaning, which is the
// right bias for a summary that must still cover the agenda.
//
// Design boundaries (deliberate):
// - Foundation only. No model, no Core ML, no network, no randomness, no async.
//   The same segments and the same embeddings always produce the same bullets.
// - `SentenceEmbedder` is the only seam. Tests (check-mmr.swift) inject
//   deterministic vectors; the shipping provider is chosen above this file
//   (`MiniLMEmbedder` when the multilingual model is downloaded, else
//   `LexicalEmbedder`), and that choice arrives here as a finished
//   `SentenceEmbedder` — this file still embeds synchronously and knows
//   nothing about models, actors, or the network. Any non-empty Float vector
//   works, including a zero vector and vectors of differing lengths.
// - Preprocessing only removes things the founder called out as noise: a
//   backchannel ("Yeah, makes sense."), a cross-speaker run that is really two
//   people, and a line with no parseable start time (a bullet promises a
//   grounded timestamp, so an untimed line cannot be one).
// - Merging never rewrites words. A merged candidate is the contiguous
//   same-speaker segment texts joined by a single space, and the bullet keeps
//   every contributing segment id so citation still resolves to real lines.

/// The only dependency injection point: text → embedding vector.
///
/// Implementations must be pure: `summarize` calls this once per candidate and
/// the result is the whole ranking signal. Returning `[]` or a zero vector is
/// allowed (everything then ties, and chronological order decides).
protocol SentenceEmbedder {
    func embed(_ text: String) -> [Float]
}

/// One summary bullet, grounded by construction.
///
/// `id` is the first contributing segment's stable id ("locale:lineIndex"), the
/// same identity the transcript UI and action-item citations already use.
/// `segmentIDs` lists every line folded into this bullet (more than one only
/// when adjacent turns of the same speaker were merged). `text` is verbatim
/// source text; merged bullets are the parts joined by one space and never
/// reworded, reordered, or truncated.
///
/// `Codable` because the bullets persist on `MeetingRecord.keyPoints`. Every
/// field is a stored fact about the source line, so the encoding is the record
/// itself — nothing is recomputed on read. Optional fields (`timestamp`,
/// `speakerLabel`, `speakerOrdinal`) encode absent as absent and decode a
/// missing key as nil, which is what lets a store written before this field
/// existed keep loading.
struct ExtractiveBullet: Identifiable, Equatable, Sendable, Codable {
    let id: String
    let segmentIDs: [String]
    let locale: String
    /// Verbatim bracket stamp of the first contributing line ("7.2s"), nil when
    /// the line carried no stamp text. `startSeconds` is what was actually
    /// parsed and is always non-nil for a bullet.
    let timestamp: String?
    let startSeconds: Double
    /// Confirmed speaker name when the founder set one, else the anonymous turn
    /// label ("Speaker 1"), else nil. Nil means unattributed — never a default
    /// speaker, and never inferred here.
    let speakerLabel: String?
    let speakerOrdinal: Int?
    let text: String

    /// "0:07" style display stamp; nil only for a non-finite start, which
    /// `summarize` never produces.
    var clockStamp: String? {
        TranscriptTiming.clockString(startSeconds)
    }

    /// More than one source line was folded into this bullet.
    var isMerged: Bool { segmentIDs.count > 1 }
}

/// The whole extractive result plus enough coverage detail to render an honest
/// caption ("6 of 6 lines" vs "8 of 23 lines considered").
struct MMRSummary: Equatable, Sendable {
    /// Selected bullets, chronological (never selection order).
    let bullets: [ExtractiveBullet]
    /// Sentences that survived preprocessing and were eligible for MMR.
    let candidateCount: Int
    /// `bullets.count`, kept explicit so callers do not conflate "empty
    /// summary" with "no candidates".
    let selectedCount: Int
    /// The λ actually used (clamped to 0...1), echoed for the caption/log.
    let lambda: Float

    /// Candidates existed but the budget kept some out.
    var isTruncated: Bool { selectedCount < candidateCount }

    /// No bullet was produced (empty transcript, or no line carried a usable
    /// start time).
    var isEmpty: Bool { bullets.isEmpty }
}

/// One preprocessed sentence: a single transcript line, or a contiguous
/// same-speaker run merged into one. Exposed (internal) so the harness can check
/// merging/filler decisions directly; product code calls `summarize`.
struct ExtractiveCandidate: Equatable, Sendable {
    let segmentIDs: [String]
    let locale: String
    let timestamp: String?
    let startSeconds: Double
    /// Last known time bound of this sentence: the last contributing line's
    /// parsed end, or that line's parsed start when the stamp carried no end.
    /// Used only for gap measurement and diagnostics, never displayed as a
    /// claim about when speech stopped.
    let endSeconds: Double?
    let speakerLabel: String?
    let speakerOrdinal: Int?
    let text: String
    /// Too short to be worth a bullet ("Yeah, makes sense."). Purely lexical:
    /// whether an edge sentence is still kept is `candidateUnits`' decision.
    let isFiller: Bool
}

enum ExtractiveSummarizer {
    /// Relevance/diversity balance. 0.6 = relevance-leaning, the shipped value.
    static let defaultLambda: Float = 0.6
    /// Bullets per summary; also the MMR budget.
    static let defaultMaxBullets = 8
    /// Same-speaker lines closer than this are one sentence.
    static let mergeGapSeconds: Double = 2.0
    /// English filler floor, in words.
    static let minimumEnglishWords = 5
    /// CJK filler floor, in Han characters. Five English words carry roughly the
    /// same content as eight Chinese characters, so the proportional threshold
    /// is expressed at that ratio rather than reusing the word count.
    static let minimumHanCharacters = 8
    /// Han share above which a line is measured in characters instead of
    /// words. Mirrors `MeetingSummarizer.promptLanguage`'s 0.15 Han/Latin
    /// ratio (checked locally so this file needs no summary-engine dependency).
    static let hanRatioThreshold: Double = 0.15

    // MARK: Public entry point

    /// Select up to `maxBullets` diverse, non-redundant transcript sentences.
    ///
    /// Degrades gracefully: fewer candidates than `maxBullets` selects all of
    /// them; no candidates yields an empty summary. The output is chronological
    /// and deterministic for a given embedder.
    static func summarize(
        segments: [TranscriptSegment],
        embed: SentenceEmbedder,
        lambda: Float = defaultLambda,
        maxBullets: Int = defaultMaxBullets
    ) -> MMRSummary {
        let effectiveLambda = clampedLambda(lambda)
        let candidates = candidateUnits(from: segments)

        guard !candidates.isEmpty else {
            return MMRSummary(
                bullets: [],
                candidateCount: 0,
                selectedCount: 0,
                lambda: effectiveLambda
            )
        }

        // Embed once per candidate, sanitizing non-finite values and then
        // L2-normalizing so the dot product is the cosine similarity. A zero
        // vector stays zero: every similarity involving it is 0, which keeps
        // the ranking total and tie-breakable instead of NaN.
        let vectors = candidates.map { normalize(sanitize(embed.embed($0.text))) }
        let query = centroid(of: vectors)
        let budget = max(0, min(maxBullets, candidates.count))

        var selected: [Int] = []
        var remaining = Array(0..<candidates.count)
        while selected.count < budget {
            guard !remaining.isEmpty else { break }
            // Seed with the first remaining candidate so a total tie (every
            // similarity zero) still takes one, deterministically.
            var bestIndex = remaining[0]
            var bestScore = -Float.infinity
            for index in remaining {
                let relevance = dot(vectors[index], query)
                var redundancy: Float = 0
                for chosen in selected {
                    redundancy = max(redundancy, dot(vectors[index], vectors[chosen]))
                }
                let score = effectiveLambda * relevance
                    - (1 - effectiveLambda) * redundancy
                // Strictly greater keeps the first (chronological) candidate on
                // a tie, so the result never depends on dictionary/set order.
                if score > bestScore {
                    bestScore = score
                    bestIndex = index
                }
            }
            selected.append(bestIndex)
            remaining.removeAll { $0 == bestIndex }
        }

        let bullets = selected.sorted().map { bullet(from: candidates[$0]) }
        return MMRSummary(
            bullets: bullets,
            candidateCount: candidates.count,
            selectedCount: bullets.count,
            lambda: effectiveLambda
        )
    }

    // MARK: Preprocessing

    /// Timed, non-empty lines → chronological → same-speaker merge → filler
    /// filter. Deterministic: sorting breaks ties by original input position.
    static func candidateUnits(from segments: [TranscriptSegment]) -> [ExtractiveCandidate] {
        // A bullet must be able to show when it was said, so only lines with a
        // parseable start survive. Segments already carrying `timing` are used
        // as-is; nothing is re-parsed from `timestamp` here (MeetingRecord
        // already did that when it built the segment).
        typealias Timed = (segment: TranscriptSegment, start: Double, end: Double?, order: Int)
        var timed: [Timed] = []
        timed.reserveCapacity(segments.count)
        for (index, segment) in segments.enumerated() {
            guard let timing = segment.timing, timing.start.isFinite else { continue }
            guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let end = timing.end.flatMap { $0.isFinite ? $0 : nil }
            timed.append((segment, timing.start, end, index))
        }
        guard !timed.isEmpty else { return [] }

        let ordered = timed.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.order < rhs.order
        }

        // Merge pass.
        struct Run {
            var segments: [TranscriptSegment]
            var start: Double
            var end: Double?
        }
        var runs: [Run] = []
        for item in ordered {
            if var last = runs.last,
               canMerge(lastSegment: last.segments[last.segments.count - 1],
                        lastStart: last.start,
                        lastEnd: last.end,
                        with: item.segment,
                        start: item.start) {
                last.segments.append(item.segment)
                if let end = item.end {
                    last.end = max(last.end ?? end, end)
                } else {
                    last.end = last.end ?? item.start
                }
                runs[runs.count - 1] = last
            } else {
                runs.append(Run(segments: [item.segment], start: item.start, end: item.end ?? item.start))
            }
        }

        var units: [ExtractiveCandidate] = runs.map { run in
            let first = run.segments[0]
            let text = run.segments
                .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: " ")
            return ExtractiveCandidate(
                segmentIDs: run.segments.map(\.id),
                locale: first.locale,
                timestamp: first.timestamp,
                startSeconds: run.start,
                endSeconds: run.end,
                speakerLabel: resolvedSpeakerLabel(first),
                speakerOrdinal: first.speakerOrdinal,
                text: text,
                isFiller: isFiller(text)
            )
        }

        // Keep the first and last substantive sentences, and never strip a
        // short meeting down to nothing: an all-filler transcript keeps every
        // line, because a thin summary is better than no summary of a meeting
        // that did happen.
        let nonFiller = units.indices.filter { !units[$0].isFiller }
        guard let firstKept = nonFiller.first, let lastKept = nonFiller.last else {
            return units
        }
        let protected = Set([firstKept, lastKept])
        units = units.indices
            .filter { !units[$0].isFiller || protected.contains($0) }
            .map { units[$0] }
        return units
    }

    /// Same speaker, same pass, and less than 2 s of silence between them.
    /// Unattributed lines never merge with each other (nil is not an identity),
    /// and lines from different recognition passes stay separate even when the
    /// text coincides.
    private static func canMerge(
        lastSegment: TranscriptSegment,
        lastStart: Double,
        lastEnd: Double?,
        with segment: TranscriptSegment,
        start: Double
    ) -> Bool {
        guard lastSegment.locale == segment.locale else { return false }
        guard sameSpeaker(lastSegment, segment) else { return false }
        let gap = start - (lastEnd ?? lastStart)
        return gap < mergeGapSeconds
    }

    private static func sameSpeaker(_ a: TranscriptSegment, _ b: TranscriptSegment) -> Bool {
        if let lhs = a.speakerOrdinal, let rhs = b.speakerOrdinal {
            return lhs == rhs
        }
        if let lhs = a.speakerTurnID, let rhs = b.speakerTurnID {
            return lhs == rhs
        }
        return false
    }

    /// Founder-confirmed name first, anonymous turn label second, nil when
    /// nothing attributed the line.
    private static func resolvedSpeakerLabel(_ segment: TranscriptSegment) -> String? {
        if let name = segment.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let label = segment.speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty {
            return label
        }
        return nil
    }

    // MARK: Filler detection

    /// English: fewer than 5 words is a backchannel. CJK: fewer than 8 Han
    /// characters. The script split reuses the summary engine's Han/Latin
    /// ratio so a mostly-English line with one Chinese word is measured in
    /// English words.
    static func isFiller(_ text: String) -> Bool {
        var han = 0
        var latin = 0
        for scalar in text.unicodeScalars {
            if isHan(scalar) {
                han += 1
            } else if CharacterSet.letters.contains(scalar) {
                latin += 1
            }
        }
        let total = han + latin
        guard total > 0 else { return true }
        if Double(han) / Double(total) >= hanRatioThreshold {
            return han < minimumHanCharacters
        }
        return wordCount(text) < minimumEnglishWords
    }

    /// Runs of letters/digits, apostrophes allowed inside a word ("don't" is
    /// one word). Punctuation-only text counts zero words.
    static func wordCount(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            let isWordCharacter = CharacterSet.alphanumerics.contains(scalar)
            if isWordCharacter {
                if !inWord {
                    count += 1
                    inWord = true
                }
            } else if scalar == "'" || scalar == "\u{2019}" {
                // An inner apostrophe keeps the word open; a leading one does
                // not start a word.
                continue
            } else {
                inWord = false
            }
        }
        return count
    }

    /// Han ideographs only — the same ranges the summary engine classifies as
    /// Han, so "中文" counts but Japanese kana / Hangul do not inflate the
    /// character floor.
    static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return true
        default:
            return false
        }
    }

    // MARK: Vector math (pure Swift Float, deterministic)

    private static func clampedLambda(_ value: Float) -> Float {
        guard value.isFinite else { return defaultLambda }
        return min(max(value, 0), 1)
    }

    private static func sanitize(_ vector: [Float]) -> [Float] {
        vector.map { $0.isFinite ? $0 : 0 }
    }

    /// L2 normalization; a zero/degenerate vector is returned unchanged so the
    /// caller's dot product is 0 rather than NaN.
    static func normalize(_ vector: [Float]) -> [Float] {
        var sum: Float = 0
        for value in vector { sum += value * value }
        let magnitude = sum.squareRoot()
        guard magnitude.isFinite, magnitude > 0 else { return vector }
        return vector.map { $0 / magnitude }
    }

    /// Cosine similarity for two normalized vectors. Differing lengths compare
    /// over the common prefix, which is the only non-crashing reading of two
    /// embeddings that disagree about dimensionality.
    static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float {
        let count = min(lhs.count, rhs.count)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<count { sum += lhs[index] * rhs[index] }
        return sum.isFinite ? sum : 0
    }

    /// Mean of the (already normalized) candidate vectors, then normalized so
    /// dot products stay cosine similarities.
    private static func centroid(of vectors: [[Float]]) -> [Float] {
        guard let first = vectors.first, !first.isEmpty else { return [] }
        var sum = [Float](repeating: 0, count: first.count)
        for vector in vectors {
            let count = min(vector.count, sum.count)
            for index in 0..<count { sum[index] += vector[index] }
        }
        let scale = 1 / Float(vectors.count)
        return normalize(sum.map { $0 * scale })
    }

    // MARK: Bullet construction

    private static func bullet(from candidate: ExtractiveCandidate) -> ExtractiveBullet {
        ExtractiveBullet(
            id: candidate.segmentIDs.first ?? candidate.locale,
            segmentIDs: candidate.segmentIDs,
            locale: candidate.locale,
            timestamp: candidate.timestamp,
            startSeconds: candidate.startSeconds,
            speakerLabel: candidate.speakerLabel,
            speakerOrdinal: candidate.speakerOrdinal,
            text: candidate.text
        )
    }
}
