import Foundation

// Deterministic, LLM-free commitment and decision spotting over a diarized
// transcript.
//
// Why this exists: the summarizer may ask a model for action items, but the
// app also needs a candidate list that is pure Foundation — no model, no
// network, no randomness — so a spotted item can be shown, audited, or used as
// a fallback without any generated text. Every field here is grounded:
//
// - `text` is a verbatim sentence slice of one stored `TranscriptSegment`.
// - `owner` is the segment's own attributed speaker (`.speakerID`), a person
//   name the tokenizer actually tagged (`.named`), or `.unknown`. It is never
//   a pronoun promoted to a name, never a default speaker, and never a guess.
// - `dueDate` comes from an `NSDataDetector` `.date` match in the sentence or
//   its immediate next sentence, or from a small, literal Mandarin relative-
//   date table ("明天", "周五前", "月底") when the detector returns nothing.
//   `dueText` always carries the verbatim span those dates were read from.
// - `context` optionally carries the preceding sentence so a terse item
//   ("I'll take care of that by Friday") is readable; the citation stays the
//   item's own segment.
//
// Conservatism: a decision is flagged only on explicit decision wording. A
// line with no commitment or decision cue yields nothing at all — absence of a
// spot is not a claim that nothing was agreed. A candidate action is not a
// confirmed task; this module spots, it does not decide for the founder.
//
// Language: cue tables are bilingual and labeled. English cues match whole
// tokens; Mandarin cues match substrings because no Chinese word segmenter is
// available on-device. Owners come from the verbatim capitalized subject plus
// the Mandarin vocative heuristic — no model and no `NLTagger` dependency.
//
// Everything is synchronous and deterministic for a given input, reference
// date, and calendar.

// MARK: - Output types

/// What was spotted. A decision is only ever produced from explicit decision
/// wording; everything else that clears a cue is an action candidate.
enum SpottedCommitmentType: String, Codable, Equatable, Sendable {
    case action
    case decision
}

/// Where an item's owner came from. The associated value is always evidence:
/// a stored speaker-turn id, or a name that appears in the sentence. `.unknown`
/// is the honest answer when neither exists — it is never filled in later by
/// inferring a person.
enum OwnerSource: Equatable, Sendable {
    /// The anonymous speaker turn the cited segment was attributed to.
    case speakerID(String)
    /// A personal name found in the sentence (tokenizer tag, or a grounded
    /// Mandarin vocative). The string is the verbatim surface.
    case named(String)
    /// No grounded owner. Includes first-person lines with no speaker
    /// attribution, delegations without a detected name, and every decision.
    case unknown

    /// Whether the owner is backed by stored evidence.
    var isGrounded: Bool {
        switch self {
        case .speakerID, .named: return true
        case .unknown: return false
        }
    }
}

/// One reviewable candidate commitment or decision.
///
/// `id` is stable for a stored transcript: it is derived from the segment's
/// stable citation id and the sentence ordinal inside that segment, so a
/// correction that leaves the line intact keeps the same id.
struct SpottedCommitment: Identifiable, Equatable, Sendable {
    let id: String
    let type: SpottedCommitmentType

    /// Verbatim sentence text, trimmed of surrounding whitespace only.
    let text: String

    /// Preceding sentence + this sentence when the item is terse and a prior
    /// sentence exists. Reading aid only; `segment` is still the citation.
    let context: String?

    let owner: OwnerSource

    /// Display label for a grounded owner: the founder-confirmed speaker name,
    /// the anonymous "Speaker N" label, or the detected personal name. Nil
    /// exactly when the owner is unknown (or when no label was stored).
    let ownerLabel: String?

    /// Absolute due date parsed from this sentence or the immediate next one.
    let dueDate: Date?

    /// The verbatim span the date was read from ("by Friday", "周五前").
    let dueText: String?

    /// The source line. Its `id`, locale, and line index are the citation.
    let segment: TranscriptSegment

    /// 0-based sentence ordinal inside `segment.text`.
    let sentenceIndex: Int

    var segmentID: String { segment.id }

    var isTerse: Bool { context != nil }
}

// MARK: - Spotter

enum CommitmentSpotter {

    // MARK: English cues

    /// First-person commitments: the speaker puts themselves on the hook.
    /// Matched as whole tokens, case-insensitively, after curly apostrophes are
    /// folded to `'`.
    static let englishFirstPersonCues = [
        "i'll", "i will", "i'm going to", "i am going to", "i'm gonna",
        "i need to", "let me"
    ]

    /// Delegations that may carry an explicit addressee name. `"needs to"` is
    /// handled separately because, without a name, it describes anything
    /// ("the build needs to pass") rather than a person.
    static let englishDelegationCues = [
        "can you", "could you", "will you", "would you", "please",
        "need you to", "needs you to"
    ]

    /// A name followed by one of these is a delegation even though the modal
    /// is third-person ("Maya needs to send the deck").
    static let englishNamedObligationCues = ["needs to", "has to", "is going to"]

    /// Explicit decision wording only. "final" is listed by the founder, but
    /// bare "final" is far too common ("the final draft"), so it is accepted
    /// only in decision-shaped phrases.
    static let englishDecisionCues = [
        "decided", "decision", "we're going with", "we are going with",
        "final decision", "final answer", "final call", "is final",
        "that's final", "it's final"
    ]

    /// Negated future wording. A line that promises *not* to do something is
    /// not a commitment to do it.
    static let englishNegativeCues = [
        "won't", "will not", "i'll not", "not going to", "am not going to",
        "don't need to", "do not need to", "no need to", "shouldn't",
        "should not", "can't", "cannot"
    ]

    // MARK: Mandarin cues

    /// First-person commitments. These are exactly the founder-specified
    /// forms; Mandarin has no word segmenter here, so they are substring cues.
    static let mandarinFirstPersonCues = [
        "我来", "我去", "我会", "我负责"
    ]

    /// Delegation wording aimed at the listener. "你负责"/"你来" always mark a
    /// delegation; "请…" is checked with `containsRequestPlease` so "申请"
    /// ("apply") is not read as a request.
    static let mandarinDelegationCues = [
        "你负责", "你来", "请你", "麻烦你", "交给你", "需要你"
    ]

    /// Explicit decision wording. "定了", "决定", "就选" are the founder's
    /// forms; "定下来" is the same explicit act and is included.
    static let mandarinDecisionCues = [
        "决定", "定了", "就选", "定下来"
    ]

    static let mandarinNegativeCues = [
        "不会", "不去", "不负责", "不需要", "不用", "没空"
    ]

    /// Literal time nouns that must never be read as a person name in the
    /// Mandarin vocative heuristic ("明天你来" is not a delegation to 明天).
    static let mandarinNonNameWords: Set<String> = [
        "明天", "今天", "昨天", "后天", "后天", "我们", "你们", "大家",
        "这个", "那个", "这里", "那里", "现在", "然后", "所以", "但是",
        "如果", "因为", "谢谢", "好的", "可以", "没事", "没问题", "时间",
        "项目", "会议", "报告", "设计", "开发", "测试", "客户", "方案",
        "周五", "周一", "周二", "周三", "周四", "周六", "周日", "周末",
        "本月", "下月", "月底", "刚才", "上面", "下面", "这边", "那边"
    ]

    /// Capitalized Latin words that are never a person: function words, time
    /// words, titles, and the request cues themselves.
    static let latinNonNameWords: Set<String> = [
        "the", "a", "an", "and", "or", "but", "so", "then", "also", "because",
        "we", "i", "you", "he", "she", "they", "it", "this", "that", "these",
        "those", "our", "my", "your", "their", "his", "her", "there", "here",
        "what", "when", "where", "who", "why", "how", "yes", "no", "not", "ok",
        "okay", "let", "lets", "please", "thanks", "thank", "sorry", "hi",
        "hello", "hey", "well", "right", "sure", "maybe", "just", "still",
        "today", "tomorrow", "yesterday", "next", "last", "first", "second",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
        "sunday", "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
        "dr", "mr", "mrs", "ms", "prof", "meeting", "speaker", "can", "could",
        "would", "should", "will", "need", "needs", "sent", "send", "review"
    ]

    /// Sentence-final periods that are actually part of an abbreviation.
    static let abbreviationWords: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "vs", "etc", "e.g",
        "i.e", "no", "st", "ave", "approx", "inc", "ltd", "co"
    ]

    /// Anaphora that make a one-sentence item dependent on the previous line.
    static let anaphoraCues = [
        "that", "this", "it", "those", "these", "them",
        "这个", "那个", "这件", "那件", "上面", "刚才", "它"
    ]

    /// Sentences at or below this many word/character units are terse enough
    /// to need the preceding sentence as context.
    static let terseUnitLimit = 12

    // MARK: Entry point

    /// Spots candidate commitments and decisions in timeline order.
    ///
    /// - Parameters:
    ///   - segments: transcript lines, normally in chronological order.
    ///   - referenceDate: anchors the Mandarin relative-date fallback only.
    ///     (NSDataDetector resolves relative English dates against the system
    ///     clock; its result is never re-anchored.)
    ///   - calendar: calendar used for date arithmetic and weekday math.
    /// - Returns: one item per sentence that clears a cue, deterministic and
    ///   in input order.
    static func spot(
        in segments: [TranscriptSegment],
        referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> [SpottedCommitment] {
        var sentences: [LocatedSentence] = []
        for segment in segments {
            for (index, text) in splitIntoSentences(segment.text).enumerated() {
                sentences.append(LocatedSentence(segment: segment, index: index, text: text))
            }
        }

        var results: [SpottedCommitment] = []
        for (position, sentence) in sentences.enumerated() {
            let lower = normalized(sentence.text)
            guard !lower.isEmpty else { continue }

            let type: SpottedCommitmentType
            if isDecision(lower) {
                type = .decision
            } else if hasCommitmentCue(lower, text: sentence.text) {
                type = .action
            } else {
                continue
            }

            let owner = resolveOwner(for: sentence, lower: lower, type: type)
            var due = detectedDate(in: sentence.text, reference: referenceDate, calendar: calendar)
            if due == nil, position + 1 < sentences.count {
                due = detectedDate(
                    in: sentences[position + 1].text,
                    reference: referenceDate,
                    calendar: calendar
                )
            }

            let context: String?
            if position > 0, isTerse(sentence.text) {
                context = sentences[position - 1].text + " " + sentence.text
            } else {
                context = nil
            }

            results.append(SpottedCommitment(
                id: "spot:\(sentence.segment.id):\(sentence.index)",
                type: type,
                text: sentence.text,
                context: context,
                owner: owner.source,
                ownerLabel: owner.label,
                dueDate: due?.date,
                dueText: due?.text,
                segment: sentence.segment,
                sentenceIndex: sentence.index
            ))
        }
        return results
    }

    // MARK: Classification

    static func isDecision(_ lower: String) -> Bool {
        containsAny(lower, englishDecisionCues) || containsAny(lower, mandarinDecisionCues)
    }

    /// Actions need a first-person commitment, an explicit delegation, or a
    /// named person with a third-person obligation. Negated future wording
    /// disqualifies the sentence.
    static func hasCommitmentCue(_ lower: String, text: String) -> Bool {
        let forgiveness = containsAny(lower, ["don't forget", "do not forget", "别忘了"])
        if !forgiveness,
           containsAny(lower, englishNegativeCues) || containsAny(lower, mandarinNegativeCues) {
            return false
        }

        if containsAny(lower, englishFirstPersonCues) { return true }
        if containsAny(lower, mandarinFirstPersonCues) { return true }
        if containsAny(lower, englishDelegationCues) { return true }
        if containsRequestPlease(text) { return true }
        if containsAny(lower, mandarinDelegationCues) { return true }
        if containsAny(lower, englishNamedObligationCues),
           delegationName(in: text) != nil {
            return true
        }
        return false
    }

    static func resolveOwner(
        for sentence: LocatedSentence,
        lower: String,
        type: SpottedCommitmentType
    ) -> (source: OwnerSource, label: String?) {
        // A decision belongs to the group, not to an individual; the speaker
        // who voiced it is not its owner.
        guard type == .action else { return (.unknown, nil) }

        if containsAny(lower, englishFirstPersonCues)
            || containsAny(lower, mandarinFirstPersonCues) {
            guard let turnID = sentence.segment.speakerTurnID else {
                return (.unknown, nil)
            }
            let storedName = PersonReferenceDerivation.normalizedSpeakerName(
                sentence.segment.speakerName
            )
            let label = storedName
                ?? sentence.segment.speakerLabel
                ?? (sentence.segment.speakerIsSelf ? "Me" : nil)
            return (.speakerID(turnID), label)
        }

        if let name = delegationName(in: sentence.text) {
            return (.named(name), name)
        }
        return (.unknown, nil)
    }

    // MARK: Delegation names

    /// The person a delegation is aimed at, if the sentence names one.
    ///
    /// Order matters:
    /// 1. Mandarin vocative ("小王，你来…", "小王你来…") — validated against a
    ///    literal non-name list, because a 2–3 character Han prefix is not
    ///    proof of a name.
    /// 2. A capitalized Latin subject that is not a function/time word.
    static func delegationName(in sentence: String) -> String? {
        if containsHan(sentence), let vocative = mandarinVocativeName(in: sentence) {
            return vocative
        }
        return capitalizedSubjectName(in: sentence)
    }

    /// Reuse Foundation's immutable date detector across spotter passes.
    ///
    /// `NSDataDetector.matches` is ~1–4 ms per call, and `spot` runs it once per
    /// cue sentence during recap / event / action composition. On a library with
    /// thousands of cue sentences that bought launch + foreground tens of
    /// seconds. `hasDateSignal` gates it: a sentence with no digit and none of
    /// the English date vocabulary (or the Mandarin date words resolved by the
    /// cheaper table anyway) cannot yield an English date, so the detector is
    /// skipped.
    private static let dateDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.date.rawValue
    )

    /// Words that plausibly begin an English date `NSDataDetector` would match.
    /// Compared as whole whitespace/punctuation-delimited words, never as
    /// substrings ("am" must not match "team"). Deliberately broad — a false
    /// positive only costs a detector call; a false negative would change
    /// behavior, so every common date form is present. Holidays that carry no
    /// weekday/month/digit are the only deliberate omission.
    private static let englishDateSignalWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
        "sunday", "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri",
        "sat", "sun", "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december", "jan",
        "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov",
        "dec", "today", "tomorrow", "yesterday", "tonight", "noon", "midnight",
        "next", "last", "this", "week", "month", "year", "weekend", "morning",
        "afternoon", "evening", "night", "o'clock", "am", "pm"
    ]

    /// True when a sentence could carry an English date: a digit alone suffices,
    /// otherwise the lowered text must contain a whole date-signal word. This is
    /// the cheap gate that keeps `NSDataDetector` off non-date sentences.
    static func hasDateSignal(_ text: String) -> Bool {
        if text.utf8.contains(where: { $0 >= 48 && $0 <= 57 }) { return true }
        let lower = text.lowercased()
        var word = ""
        for ch in lower {
            if ch.isLetter || ch == "'" || ch == "’" {
                word.append(ch)
            } else if !word.isEmpty {
                if englishDateSignalWords.contains(word) { return true }
                word.removeAll(keepingCapacity: true)
            }
        }
        return !word.isEmpty && englishDateSignalWords.contains(word)
    }

    /// A Mandarin vocative: 2–4 Han characters at the start of the sentence,
    /// followed by a comma and a request cue, or directly by 你/请. Validated
    /// against `mandarinNonNameWords`, so ordinary time/noun phrases cannot
    /// become a fabricated owner.
    static func mandarinVocativeName(in sentence: String) -> String? {
        let characters = Array(sentence)
        var start = 0
        while start < characters.count, characters[start].isWhitespace { start += 1 }
        var end = start
        while end < characters.count, isHan(characters[end]), end - start < 4 {
            end += 1
        }
        let run = String(characters[start..<end])
        guard (2...4).contains(run.count), !mandarinNonNameWords.contains(run) else {
            return nil
        }
        guard end < characters.count else { return nil }
        let next = characters[end]
        if next == "你" || next == "请" { return run }
        if "，,、：:".contains(next) {
            var after = end + 1
            while after < characters.count, characters[after].isWhitespace { after += 1 }
            if after < characters.count {
                let follower = String(characters[after..<min(characters.count, after + 1)])
                if ["你", "请", "麻", "拜", "帮"].contains(follower) { return run }
            }
        }
        return nil
    }

    /// A capitalized Latin token that is not a function/time word. Only used
    /// when a delegation cue is present, and never for the pronoun "I".
    static func capitalizedSubjectName(in sentence: String) -> String? {
        var word = ""
        var results: [String] = []
        func flush() {
            defer { word = "" }
            guard word.count >= 2, let first = word.first, first.isUppercase else { return }
            guard word != "I" else { return }
            let key = word.lowercased()
            if latinNonNameWords.contains(key) { return }
            results.append(word)
        }
        for character in sentence {
            if character.isLetter || character == "'" || character == "’" {
                word.append(character)
            } else {
                flush()
            }
        }
        flush()
        return results.first
    }

    // MARK: Dates

    /// `NSDataDetector` date match (English "by Friday", "tomorrow", "next
    /// week"), else the literal Mandarin table. The returned text is the exact
    /// span from `text`.
    static func detectedDate(
        in text: String,
        reference: Date,
        calendar: Calendar
    ) -> (date: Date, text: String)? {
        if hasDateSignal(text), let detector = dateDetector {
            let whole = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in detector.matches(in: text, options: [], range: whole) {
                guard let date = match.date else { continue }
                guard let range = Range(match.range, in: text) else { continue }
                let span = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !span.isEmpty else { continue }
                return (date, span)
            }
        }
        return mandarinRelativeDate(in: text, reference: reference, calendar: calendar)
    }

    /// Literal Mandarin relative dates. Every entry is a fixed phrase that
    /// appears verbatim in the sentence; the result is computed from
    /// `reference`, so the harness is deterministic. Longest match at the
    /// earliest position wins ("下周五" beats "周五").
    static func mandarinRelativeDate(
        in text: String,
        reference: Date,
        calendar: Calendar
    ) -> (date: Date, text: String)? {
        // Fast path: every entry is a fixed Han phrase, so a sentence with no
        // Han character cannot match. This guard also removes the ~90 eager
        // `consider` calls and their `calendar.date(byAdding:)` arithmetic that
        // previously ran for every English cue sentence during whole-library
        // recap/event/action composition.
        guard containsHan(text) else { return nil }
        guard let today = calendar.dateInterval(of: .day, for: reference)?.start else {
            return nil
        }

        var bestRange: Range<String.Index>?
        var bestDate: Date?

        func consider(_ needle: String, _ date: Date?) {
            guard let date else { return }
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: needle, range: searchStart..<text.endIndex) {
                let length = text.distance(from: range.lowerBound, to: range.upperBound)
                if let current = bestRange {
                    let currentLength = text.distance(
                        from: current.lowerBound,
                        to: current.upperBound
                    )
                    if range.lowerBound < current.lowerBound
                        || (range.lowerBound == current.lowerBound && length > currentLength) {
                        bestRange = range
                        bestDate = date
                    }
                } else {
                    bestRange = range
                    bestDate = date
                }
                searchStart = range.upperBound
            }
        }

        func day(_ offset: Int) -> Date? {
            calendar.date(byAdding: .day, value: offset, to: today)
        }

        func weekday(_ target: Int, weeksAhead: Int) -> Date? {
            let current = calendar.component(.weekday, from: today)
            var delta = (target - current + 7) % 7
            delta += weeksAhead * 7
            return calendar.date(byAdding: .day, value: delta, to: today)
        }

        func endOfMonth(monthsAhead: Int) -> Date? {
            guard let start = calendar.dateInterval(of: .month, for: reference)?.start,
                  let shifted = calendar.date(byAdding: .month, value: monthsAhead, to: start),
                  let interval = calendar.dateInterval(of: .month, for: shifted) else {
                return nil
            }
            return calendar.date(byAdding: .second, value: -1, to: interval.end)
        }

        let weekdayCharacters: [(Character, Int)] = [
            ("一", 2), ("二", 3), ("三", 4), ("四", 5),
            ("五", 6), ("六", 7), ("日", 1), ("天", 1)
        ]
        for (character, target) in weekdayCharacters {
            for prefix in ["下周", "下星期", "下礼拜"] {
                consider(prefix + String(character), weekday(target, weeksAhead: 1))
            }
            for prefix in ["本周", "这周", "这个星期", "本星期", "周", "星期", "礼拜"] {
                consider(prefix + String(character), weekday(target, weeksAhead: 0))
            }
        }

        consider("下个月底", endOfMonth(monthsAhead: 1))
        consider("这个月底", endOfMonth(monthsAhead: 0))
        consider("月底", endOfMonth(monthsAhead: 0))
        consider("下个月", calendar.date(byAdding: .month, value: 1, to: today))
        consider("大后天", day(3))
        consider("后天", day(2))
        consider("明天", day(1))
        consider("明日", day(1))
        consider("今天", day(0))
        consider("今日", day(0))
        consider("下周", weekday(2, weeksAhead: 1))

        guard let range = bestRange, let date = bestDate else { return nil }
        return (date, String(text[range]))
    }

    // MARK: Context

    /// Terse: short sentence, or one that points back with "that"/"这个".
    static func isTerse(_ text: String) -> Bool {
        let lower = normalized(text)
        if containsAny(lower, anaphoraCues) { return true }
        return unitCount(lower) <= terseUnitLimit
    }

    /// Latin word tokens plus one unit per Han character. Deterministic and
    /// language-agnostic enough for a threshold.
    static func unitCount(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if isHan(scalar) {
                count += 1
                inWord = false
            } else if CharacterSet.alphanumerics.contains(scalar) || scalar.value == 39 {
                if !inWord { count += 1 }
                inWord = true
            } else {
                inWord = false
            }
        }
        return count
    }

    // MARK: Text helpers

    static func normalized(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
    }

    /// Whole-token match for ASCII cues, substring match for CJK cues.
    ///
    /// The caller always passes `normalized` (lowercased, straight-apostrophe)
    /// text and the cue tables are lowercase, so there is no case or
    /// punctuation folding to do here. A plain substring search with ASCII
    /// `[a-z0-9]` word boundaries reproduces the old `(?i)(?<![a-z0-9])…(?![a-z0-9])`
    /// regex exactly, but without compiling a regular expression on every cue
    /// of every sentence — that per-call compilation was the launch/foreground
    /// cost in recap/event/action composition.
    static func containsToken(_ text: String, _ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        if token.unicodeScalars.allSatisfy({ $0.isASCII }) {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: token, range: searchStart..<text.endIndex) {
                if isTokenBoundary(text, before: range.lowerBound),
                   isTokenBoundary(text, after: range.upperBound) {
                    return true
                }
                searchStart = text.index(after: range.lowerBound)
            }
            return false
        }
        return text.contains(token)
    }

    /// The boundary the old regex encoded: the character before/after a match
    /// must not be ASCII alphanumeric.
    private static func isTokenBoundary(_ text: String, before index: String.Index) -> Bool {
        guard index > text.startIndex else { return true }
        let ch = text[text.index(before: index)]
        guard let ascii = ch.asciiValue else { return true }
        let v = UInt8(ascii)
        return !((48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v))
    }

    private static func isTokenBoundary(_ text: String, after index: String.Index) -> Bool {
        guard index < text.endIndex else { return true }
        let ch = text[index]
        guard let ascii = ch.asciiValue else { return true }
        let v = UInt8(ascii)
        return !((48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v))
    }

    static func containsAny(_ text: String, _ cues: [String]) -> Bool {
        cues.contains { containsToken(text, $0) }
    }

    /// "请" as a request, excluding compounds such as "申请" (apply) and
    /// "邀请" (invite). Substring-based because CJK has no tokenizer here.
    static func containsRequestPlease(_ text: String) -> Bool {
        let characters = Array(normalized(text))
        let blocking: Set<Character> = ["申", "邀", "提", "呈", "报", "恳", "敬"]
        for (index, character) in characters.enumerated() where character == "请" {
            if index > 0, blocking.contains(characters[index - 1]) { continue }
            return true
        }
        return false
    }

    static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isHan)
    }

    static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value)
            || (0x3400...0x4DBF).contains(scalar.value)
    }

    static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1 && character.unicodeScalars.allSatisfy(isHan)
    }

    // MARK: Sentence splitting

    /// Splits one stored line into verbatim sentences on `. ! ? ; 。！？；…`
    /// and newlines. A period inside a number ("3.5") or a common abbreviation
    /// ("Mr.") is not a boundary. Whitespace-only fragments are dropped;
    /// everything else is preserved byte-for-byte apart from outer trimming.
    static func splitIntoSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var start = text.startIndex
        var index = text.startIndex

        func flush(upTo end: String.Index) {
            let raw = text[start..<end]
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { sentences.append(trimmed) }
        }

        while index < text.endIndex {
            let character = text[index]
            var boundary = false
            if character == "\n" {
                boundary = true
            } else if "!?;。！？；…".contains(character) {
                boundary = true
            } else if character == "." {
                boundary = isSentencePeriod(text, at: index)
            }

            if boundary {
                var end = text.index(after: index)
                while end < text.endIndex, "”’\"')）】」』".contains(text[end]) {
                    end = text.index(after: end)
                }
                flush(upTo: end)
                start = end
                index = end
                continue
            }
            index = text.index(after: index)
        }
        flush(upTo: text.endIndex)
        return sentences
    }

    static func isSentencePeriod(_ text: String, at index: String.Index) -> Bool {
        let next = text.index(after: index)
        if next < text.endIndex, let ascii = text[next].asciiValue, (48...57).contains(ascii) {
            return false
        }
        var start = index
        while start > text.startIndex {
            let previous = text.index(before: start)
            guard text[previous].isLetter else { break }
            start = previous
        }
        let word = text[start..<index].lowercased()
        return !abbreviationWords.contains(word)
    }
}

// MARK: - Internal sentence view

/// One sentence plus the segment it came from. Internal only; the public
/// output carries the same facts in `SpottedCommitment`.
struct LocatedSentence {
    let segment: TranscriptSegment
    let index: Int
    let text: String
}
