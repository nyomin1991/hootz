import Foundation

// Deterministic, model-free `SentenceEmbedder` for the extractive summary.
//
// Why a lexical embedder ships first: the shipped summary path must work with
// no model, no Core ML, no network, and no asset download. A term-frequency
// bag of words over Latin word tokens and CJK character bigrams gives MMR a
// real relevance signal on a fresh install, and it is exactly reproducible:
// the same text always yields the same vector, on every device and every
// launch. The multilingual-MiniLM provider is a later slice behind the same
// `SentenceEmbedder` seam; nothing above this file changes when it lands.
//
// Why hashed features instead of a growing vocabulary: a vector built from a
// per-document sorted vocabulary would put the same word at different indices
// in different sentences, and the MMR dot product compares index positions.
// The hashing trick maps every feature to a bucket in a fixed-width vector, so
// index i means the same thing in every vector. Collisions are possible and
// harmless for cosine ranking (they only add a small shared weight), and the
// hash is FNV-1a over UTF-8 bytes rather than Swift's randomized `Hasher`, so
// the numbers are stable across processes.
//
// Feature extraction:
// - Latin: maximal runs of letters/digits, lowercased, with an inner
//   apostrophe kept ("don't" is one token). "Send demo." and "send demo" are
//   therefore identical vectors.
// - CJK: each run of Han/Hiragana/Katakana/Hangul characters is decomposed
//   into overlapping bigrams ("明天开会" → 明天, 天开, 开会), which is the
//   standard segmentation-free reading for Chinese without a word segmenter.
//   A single-character run falls back to that one character.
//
// What this is not: it has no IDF, no synonyms, no stemming, and no notion of
// word order beyond the bigrams. That is deliberate — the embedder only ranks
// sentences; the bullet text itself is always the verbatim transcript line, so
// a weak ranking costs a less interesting summary, never a false claim.

/// Deterministic bag-of-words sentence embedder. Pure: no state, no randomness,
/// no I/O; `embed` is a function of its input and the fixed `dimension`.
struct LexicalEmbedder: SentenceEmbedder {
    /// Bucket count. Large enough that two unrelated short sentences rarely
    /// share a bucket, small enough that one meeting's vectors stay cheap.
    static let defaultDimension = 2048

    let dimension: Int

    init(dimension: Int = LexicalEmbedder.defaultDimension) {
        self.dimension = max(1, dimension)
    }

    /// Term-frequency bag of words, L2-normalized so `ExtractiveSummarizer.dot`
    /// is a cosine similarity. Text with no usable feature returns a zero
    /// vector of the same width: the summarizer already treats a zero vector
    /// as "no similarity" instead of dividing by zero.
    func embed(_ text: String) -> [Float] {
        var counts: [Int: Float] = [:]
        for feature in Self.features(in: text) {
            let bucket = Self.bucket(for: feature, dimension: dimension)
            counts[bucket, default: 0] += 1
        }
        guard !counts.isEmpty else {
            return [Float](repeating: 0, count: dimension)
        }
        var vector = [Float](repeating: 0, count: dimension)
        for (bucket, count) in counts { vector[bucket] = count }

        var sum: Float = 0
        for value in vector { sum += value * value }
        let magnitude = sum.squareRoot()
        guard magnitude.isFinite, magnitude > 0 else { return vector }
        return vector.map { $0 / magnitude }
    }

    // MARK: Cosine

    /// Cosine similarity of two embedder outputs. Both are already normalized,
    /// so this is the dot product; differing widths (a caller that embedded
    /// with another dimension) compare over the common prefix, the same rule
    /// `ExtractiveSummarizer.dot` uses.
    static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Float {
        let count = min(lhs.count, rhs.count)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<count { sum += lhs[index] * rhs[index] }
        return sum.isFinite ? sum : 0
    }

    // MARK: Feature extraction

    /// Latin word tokens plus CJK bigrams, in input order. Exposed (internal)
    /// so the harness can check tokenization without reverse-engineering
    /// buckets.
    static func features(in text: String) -> [String] {
        var features: [String] = []
        var latin = ""
        var cjk: [Character] = []

        func flushLatin() {
            guard !latin.isEmpty else { return }
            features.append("w:" + latin.lowercased())
            latin = ""
        }

        func flushCJK() {
            guard !cjk.isEmpty else { return }
            if cjk.count == 1 {
                features.append("c:" + String(cjk[0]))
            } else {
                for index in 0..<(cjk.count - 1) {
                    features.append("c:" + String(cjk[index]) + String(cjk[index + 1]))
                }
            }
            cjk.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                flushLatin()
                cjk.append(Character(scalar))
            } else if CharacterSet.alphanumerics.contains(scalar) {
                flushCJK()
                latin.unicodeScalars.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                // An inner apostrophe keeps the token open; a leading one does
                // not start a token.
                if !latin.isEmpty { latin.unicodeScalars.append("'") }
            } else {
                flushLatin()
                flushCJK()
            }
        }
        flushLatin()
        flushCJK()
        return features
    }

    /// FNV-1a over the UTF-8 bytes of `feature`, reduced to a bucket. Stable
    /// across launches and platforms; never Swift's seeded `Hasher`.
    static func bucket(for feature: String, dimension: Int) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in feature.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1_0000_0000_01b3
        }
        return Int(hash % UInt64(max(1, dimension)))
    }

    /// Han ideographs plus the other CJK scripts a bilingual meeting can
    /// contain. Kana/Hangul are kept as bigrams for the same reason Han is:
    /// no on-device word segmenter for them either.
    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xF900...0xFAFF, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    // MARK: Self-check

    /// Short in-file invariant check, exercised by the integration harness so a
    /// future edit to tokenization or normalization fails loudly. Empty result
    /// means every invariant holds. Pure and cheap; production code never calls
    /// it.
    static func selfCheck() -> [String] {
        var failures: [String] = []
        let embedder = LexicalEmbedder(dimension: 2048)

        func norm(_ vector: [Float]) -> Float {
            vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        }

        let first = embedder.embed("We decided to send the investor deck by Friday.")
        let second = embedder.embed("We decided to send the investor deck by Friday.")
        if first != second { failures.append("embedding is not deterministic") }
        if first.count != 2048 { failures.append("embedding width is not the requested dimension") }
        if abs(norm(first) - 1) > 0.0001 { failures.append("embedding is not L2-normalized") }

        let reordered = embedder.embed("send the investor deck We decided by Friday to")
        if abs(cosine(first, reordered) - 1) > 0.0001 {
            failures.append("word order should not change a bag-of-words vector")
        }

        let reworded = embedder.embed("we decided to SEND the investor deck by friday")
        if abs(cosine(first, reworded) - 1) > 0.0001 {
            failures.append("case and punctuation should not change the vector")
        }

        let unrelated = embedder.embed("The rooftop garden needs new drainage.")
        if cosine(first, unrelated) > 0.25 {
            failures.append("unrelated sentences are too similar")
        }

        let empty = embedder.embed("   …  ")
        if empty.contains(where: { $0 != 0 }) { failures.append("no-feature text should be a zero vector") }

        let mandarin = embedder.embed("明天开会讨论预算")
        let nearMandarin = embedder.embed("明天开会讨论预算和排期")
        let otherMandarin = embedder.embed("屋顶花园需要新的排水")
        if cosine(mandarin, nearMandarin) <= cosine(mandarin, otherMandarin) {
            failures.append("CJK bigram similarity does not prefer shared text")
        }

        if features(in: "don't ask").first != "w:don't" {
            failures.append("an inner apostrophe should stay inside the token")
        }
        if features(in: "明天开会").count != 3 {
            failures.append("a 4-character Han run should produce 3 bigrams")
        }
        return failures
    }
}
