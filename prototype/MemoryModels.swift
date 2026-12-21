import Foundation

enum MemoryKind: String, Codable, Hashable, Sendable {
    case meeting
    case note
}

struct MemoryLink: Codable, Hashable, Sendable, Identifiable {
    var kind: MemoryKind
    var id: UUID
}

struct NoteRecord: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var title: String
    var body: String
    var modifiedAt: Date
    var links: [MemoryLink]
}

/// Structured timing parsed from a transcript line stamp. `end` is non-nil
/// only when the stamp itself carried one ("[12.3-15.9s]"); it is never
/// inferred from the next line, the pass length, or the locale.
struct SegmentTiming: Equatable, Sendable {
    let start: Double
    let end: Double?
}

/// Parses and formats transcript line stamps.
enum TranscriptTiming {
    /// Parses bracket content like "7.2s" (start only) or "7.2-15.9s"
    /// (start and end); nil for anything that is not one or two clean
    /// non-negative numbers.
    static func parse(_ stamp: String?) -> SegmentTiming? {
        guard var value = stamp?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.hasSuffix("s") || value.hasSuffix("S") { value.removeLast() }
        guard !value.isEmpty else { return nil }
        let hyphens = value.filter { $0 == "-" }.count
        if hyphens == 1, let separator = value.firstIndex(of: "-") {
            let startText = String(value[..<separator])
            let endText = String(value[value.index(after: separator)...])
            guard let start = Double(startText), let end = Double(endText),
                  start >= 0, end >= 0, end > start else { return nil }
            return SegmentTiming(start: start, end: end)
        }
        guard hyphens == 0, let start = Double(value), start >= 0 else { return nil }
        return SegmentTiming(start: start, end: nil)
    }

    /// "0:07" below an hour, "1:02:33" from an hour up; nil for negative or
    /// non-finite input.
    static func clockString(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let total = Int(seconds.rounded(.down))
        let secondsPart = total % 60
        let minutesPart = (total / 60) % 60
        let hoursPart = total / 3600
        if hoursPart > 0 {
            return "\(hoursPart):\(twoDigits(minutesPart)):\(twoDigits(secondsPart))"
        }
        return "\(total / 60):\(twoDigits(secondsPart))"
    }

    private static func twoDigits(_ value: Int) -> String {
        value < 10 ? "0\(value)" : "\(value)"
    }
}

struct TranscriptSegment: Identifiable, Equatable, Sendable {
    let id: String
    let locale: String
    let lineIndex: Int
    let text: String
    /// Verbatim bracket content of the line's leading stamp, e.g. "7.2s";
    /// corrections rebuild the identical line from it.
    let timestamp: String?
    /// Structured timing parsed from the stamp; nil when unparseable.
    let timing: SegmentTiming?
    /// Id of the anonymous speaker turn ("speaker1:en-US:3") this line was
    /// attributed to, or nil when nothing attributed it. Speaker evidence is
    /// stored on the meeting (`MeetingRecord.speakerTurns`), keyed by segment
    /// id, so a text correction cannot delete or invent a label. A nil value
    /// means unknown — never a default speaker.
    let speakerTurnID: String?
    /// Display label ("Speaker 1") of that turn; nil together with the id.
    /// Anonymous by construction: no name is stored or inferred here.
    let speakerLabel: String?
    /// Ordinal of the owning anonymous turn, when one attributed this line.
    /// The ordinal is stable per meeting, which is what a speaker name is
    /// keyed to; nil means unattributed.
    let speakerOrdinal: Int?
    /// The founder-confirmed display name for this speaker ordinal, if any
    /// (`MeetingRecord.speakerNames`). Purely a label: transcript text is
    /// never rewritten by naming.
    let speakerName: String?
    /// Whether the founder marked this speaker ordinal as themselves
    /// ("This is me"). Never inferred; defaults to false.
    let speakerIsSelf: Bool

    init(
        id: String,
        locale: String,
        lineIndex: Int,
        text: String,
        timestamp: String?,
        timing: SegmentTiming? = nil,
        speakerTurnID: String? = nil,
        speakerLabel: String? = nil,
        speakerOrdinal: Int? = nil,
        speakerName: String? = nil,
        speakerIsSelf: Bool = false
    ) {
        self.id = id
        self.locale = locale
        self.lineIndex = lineIndex
        self.text = text
        self.timestamp = timestamp
        self.timing = timing
        self.speakerTurnID = speakerTurnID
        self.speakerLabel = speakerLabel
        self.speakerOrdinal = speakerOrdinal
        self.speakerName = speakerName
        self.speakerIsSelf = speakerIsSelf
    }
}

/// Deterministic, citable person-name extraction over one meeting's stored
/// transcript plus the speaker names the founder confirmed.
///
/// Rules (deliberately conservative — a missed suggestion is cheaper than an
/// invented person):
/// - Only Latin-script word surfaces are considered: a token must start with
///   an uppercase letter, contain at least one lowercase letter (so "API" is
///   not a person), be 2–24 characters, and not be a known stopword/title.
/// - A token at the start of a sentence is skipped, because a capital there
///   says nothing about it being a name.
/// - Every occurrence must come from stored transcript text; each suggestion
///   cites the segment ids it was found in. No model, no network, no name
///   list, no inference from audio.
/// - A confirmed speaker name (`MeetingRecord.speakerNames`) becomes
///   `.saidBy` over **exactly** that ordinal's turns. Text occurrences of the
///   same name outside those turns stay a separate `.mentioned` reference;
///   the two are never merged, so a line spoken by a named speaker is never
///   also cited as a mention, and a mention is never upgraded to said-by on
///   the strength of the spelling alone.
/// - A speaker marked "This is me" with no confirmed name contributes no
///   reference: "Me" is a label, not a cited name.
/// - Same-spelling ambiguity (two people called Jen) is not resolved here;
///   the reference stays one reviewable suggestion keyed by the surface name.
/// - Output order is deterministic: by first cited segment in the timeline,
///   then by id.
enum PersonReferenceDerivation {
    static let nameLengthRange = 2...24

    /// Sentence-initial English function words, weekdays/months, and common
    /// titles. Matching is case-insensitive.
    static let stopwords: Set<String> = [
        "the", "a", "an", "and", "but", "or", "so", "then", "also", "because",
        "we", "i", "you", "he", "she", "they", "it", "this", "that", "these",
        "those", "our", "my", "your", "their", "his", "her", "there", "here",
        "what", "when", "where", "who", "why", "how", "yes", "no", "not", "ok",
        "okay", "let", "lets", "please", "thanks", "thank", "sorry", "hi",
        "hello", "hey", "well", "right", "sure", "maybe", "just", "still",
        "today", "tomorrow", "yesterday", "next", "last", "first", "second",
        "third", "monday", "tuesday", "wednesday", "thursday", "friday",
        "saturday", "sunday", "january", "february", "march", "april", "may",
        "june", "july", "august", "september", "october", "november",
        "december", "dr", "mr", "mrs", "ms", "prof", "meeting", "speaker"
    ]

    /// Rebuilds every reference for one meeting from its current transcript
    /// and confirmed speaker labels. Pure and deterministic, so a correction
    /// that removes a name's last occurrence drops its reference, while
    /// every surviving reference keeps the same id.
    static func derive(from meeting: MeetingRecord, includeMentions: Bool = true) -> [PersonReference] {
        let segments = meeting.chronologicalSegments
        guard !segments.isEmpty else { return [] }
        let timelineIDs = segments.map(\.id)
        var position: [String: Int] = [:]
        for (index, id) in timelineIDs.enumerated() where position[id] == nil {
            position[id] = index
        }

        // Mention surfaces from the text only.
        var surface: [String: String] = [:]
        var mentions: [String: [String]] = [:]
        for segment in segments where includeMentions {
            for token in nameCandidates(in: segment.text) {
                let key = token.lowercased()
                if surface[key] == nil { surface[key] = token }
                var cited = mentions[key] ?? []
                if cited.last != segment.id { cited.append(segment.id) }
                mentions[key] = cited
            }
        }

        var references: [PersonReference] = []
        var ownedByNamedSpeaker: [String: Set<String>] = [:]
        let turns = meeting.speakerTurns ?? []
        for (ordinal, rawName) in (meeting.speakerNames ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let name = normalizedSpeakerName(rawName) else { continue }
            let key = name.lowercased()
            let ownTurns = turns.filter { $0.ordinal == ordinal }
            let owned = Set(ownTurns.flatMap(\.segmentIDs))
            // No turns means no speaking evidence: never turn a label into a
            // said-by claim.
            guard !ownTurns.isEmpty, !owned.isEmpty else { continue }
            let ordered = timelineIDs.filter { owned.contains($0) }
            guard !ordered.isEmpty else { continue }
            references.append(PersonReference(
                id: "person:\(key)",
                displayName: name,
                relation: .saidBy,
                speakerTurnIDs: ownTurns.map(\.id),
                evidenceSegmentIDs: ordered,
                sessionIDs: [meeting.id]
            ))
            ownedByNamedSpeaker[key, default: []].formUnion(owned)
        }

        for (key, cited) in mentions {
            // A named speaker's own lines are cited by the said-by reference
            // above, never a second time as a mention: the relations stay
            // strictly distinct.
            let owned = ownedByNamedSpeaker[key] ?? []
            let remaining = Set(cited).subtracting(owned)
            let ordered = timelineIDs.filter { remaining.contains($0) }
            guard !ordered.isEmpty else { continue }
            references.append(PersonReference(
                id: "person:\(key):mentioned",
                displayName: surface[key] ?? key,
                relation: .mentioned,
                speakerTurnIDs: nil,
                evidenceSegmentIDs: ordered,
                sessionIDs: [meeting.id]
            ))
        }

        return references.sorted { lhs, rhs in
            let left = lhs.evidenceSegmentIDs.compactMap { position[$0] }.min() ?? .max
            let right = rhs.evidenceSegmentIDs.compactMap { position[$0] }.min() ?? .max
            if left != right { return left < right }
            return lhs.id < rhs.id
        }
    }

    /// Trimmed, whitespace-collapsed speaker name (capped at 40 characters);
    /// nil for blank input.
    static func normalizedSpeakerName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let capped = String(collapsed.prefix(40)).trimmingCharacters(in: .whitespaces)
        return capped.isEmpty ? nil : capped
    }

    static func citedName(_ name: String, in text: String) -> String? {
        guard !name.isEmpty else { return nil }
        if name.unicodeScalars.allSatisfy(\.isASCII) {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            let pattern = "(?i)(?<![\\p{L}\\p{N}])\(escaped)(?![\\p{L}\\p{N}])"
            guard let range = text.range(of: pattern, options: .regularExpression) else { return nil }
            return String(text[range])
        }
        guard let range = text.range(of: name) else { return nil }
        return String(text[range])
    }

    /// Candidate name surfaces in one transcript line, in order. Only
    /// capitalized, non-sentence-initial Latin-script words qualify; nothing
    /// outside the stored text is consulted.
    static func nameCandidates(in text: String) -> [String] {
        var candidates: [String] = []
        var atSentenceStart = true
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter {
                var end = text.index(after: index)
                var word = String(character)
                while end < text.endIndex {
                    let next = text[end]
                    if next.isLetter {
                        word.append(next)
                        end = text.index(after: end)
                        continue
                    }
                    if next == "'" || next == "’" || next == "-" {
                        let after = text.index(after: end)
                        if after < text.endIndex, text[after].isLetter {
                            word.append(next)
                            end = after
                            continue
                        }
                    }
                    break
                }
                if !atSentenceStart, isNameCandidate(word) {
                    candidates.append(word)
                }
                atSentenceStart = false
                index = end
                continue
            }
            if "。！？.!?;:".contains(character) {
                atSentenceStart = true
            }
            index = text.index(after: index)
        }
        return candidates
    }

    static func isNameCandidate(_ word: String) -> Bool {
        guard nameLengthRange.contains(word.count) else { return false }
        guard let first = word.first, first.isUppercase else { return false }
        guard word.contains(where: \.isLowercase) else { return false }
        guard word.filter(\.isLetter).count >= 2 else { return false }
        return !stopwords.contains(word.lowercased())
    }
}

extension TranscriptSegment {
    /// Reconstructable identity of a transcript segment in the current
    /// flat-pass format (C1 foundation): the triple (owning meeting UUID,
    /// pass locale, line ordinal). The meeting UUID is implicit — segments
    /// are always derived from one `MeetingRecord` — so the stored citation
    /// form stays `"locale:lineIndex"` exactly as existing citation IDs and
    /// timestamp/line-index correction already use; nothing about evidence
    /// citation or editing changes. The ID is a pure function of the stored
    /// pass text's line structure, so it is persistently reconstructable
    /// across restores, and later parts (C2–C5) reference segments through
    /// this same function.
    static func stableID(locale: String, lineIndex: Int) -> String {
        "\(locale):\(lineIndex)"
    }

    /// Clock-style stamp for display: "0:07", "0:07–0:15" only when the
    /// stamp carried an end, the verbatim stamp when unparseable, nil when
    /// the line has no stamp.
    var displayStamp: String? {
        guard let timing else { return timestamp }
        guard let start = TranscriptTiming.clockString(timing.start) else { return timestamp }
        guard let end = timing.end, end > timing.start,
              let endText = TranscriptTiming.clockString(end) else { return start }
        return "\(start)–\(endText)"
    }

    /// Total order that interleaves segments from independent recognition
    /// passes into one timeline: by actual start when known (unstamped
    /// lines first), then pass order, then line index. Unique lane+line
    /// pairs make it total, so sorting is deterministic.
    static func timelineOrder(
        _ lhs: (start: Double?, lane: Int, line: Int),
        _ rhs: (start: Double?, lane: Int, line: Int)
    ) -> Bool {
        switch (lhs.start, rhs.start) {
        case (nil, nil): break
        case (nil, _): return true
        case (_, nil): return false
        case (let left?, let right?) where left != right: return left < right
        default: break
        }
        if lhs.lane != rhs.lane { return lhs.lane < rhs.lane }
        return lhs.line < rhs.line
    }
}

extension MeetingRecord {
    /// Existing passes are line-based. Keeping the locale and ordinal stable
    /// lets a correction change the content without breaking a source link.
    /// Each non-empty line becomes one segment; a leading "[12.3s]" or
    /// "[12.3-15.9s]" stamp is kept verbatim in `timestamp` and parsed into
    /// structured `timing`. Speaker labels come from the meeting's stored
    /// turns, matched by this segment's stable id; a line outside every turn
    /// stays unattributed.
    var segments: [TranscriptSegment] {
        var speakerBySegment: [String: SpeakerTurn] = [:]
        for turn in speakerTurns ?? [] {
            for segmentID in turn.segmentIDs where speakerBySegment[segmentID] == nil {
                speakerBySegment[segmentID] = turn
            }
        }
        return passes.flatMap { pass in
            pass.text.components(separatedBy: "\n").enumerated().compactMap { index, line in
                var text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                var timestamp: String?
                var timing: SegmentTiming?
                if text.first == "[", let bracket = text.firstIndex(of: "]") {
                    let candidate = text[text.index(after: text.startIndex)..<bracket]
                    if candidate.hasSuffix("s"), candidate.dropLast().contains(where: \.isNumber),
                       candidate.dropLast().allSatisfy({ $0.isNumber || ".,+-".contains($0) }) {
                        timestamp = String(candidate)
                        timing = TranscriptTiming.parse(timestamp)
                        text = String(text[text.index(after: bracket)...]).trimmingCharacters(in: .whitespaces)
                    }
                }
                guard !text.isEmpty else { return nil }
                let id = TranscriptSegment.stableID(locale: pass.locale, lineIndex: index)
                let speaker = speakerBySegment[id]
                return TranscriptSegment(
                    id: id,
                    locale: pass.locale,
                    lineIndex: index,
                    text: text,
                    timestamp: timestamp,
                    timing: timing,
                    speakerTurnID: speaker?.id,
                    speakerLabel: speaker?.displayLabel,
                    speakerOrdinal: speaker?.ordinal,
                    speakerName: speaker.flatMap { speakerName(ordinal: $0.ordinal) },
                    speakerIsSelf: speaker.map { isSelfSpeaker(ordinal: $0.ordinal) } ?? false
                )
            }
        }
    }

    /// All segments from every pass merged into one timeline by
    /// `timelineOrder`, so independent recognition passes can be shown
    /// interleaved instead of as separate sections.
    var chronologicalSegments: [TranscriptSegment] {
        chronologicalSegments(from: segments)
    }

    private func chronologicalSegments(from all: [TranscriptSegment]) -> [TranscriptSegment] {
        guard !all.isEmpty else { return [] }
        var keyed: [(start: Double?, lane: Int, line: Int, segment: TranscriptSegment)] = []
        var seen = Set<String>()
        for (lane, pass) in passes.enumerated() {
            guard seen.insert(pass.locale).inserted else { continue }
            for segment in all where segment.locale == pass.locale {
                keyed.append((segment.timing?.start, lane, segment.lineIndex, segment))
            }
        }
        return keyed
            .sorted { TranscriptSegment.timelineOrder(($0.start, $0.lane, $0.line), ($1.start, $1.lane, $1.line)) }
            .map { $0.segment }
    }

    /// Case- and whitespace-insensitive text key used only to notice that two
    /// passes produced the same words. It never rewrites or selects text.
    static func duplicateKey(_ text: String) -> String {
        let folded = text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return folded.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
    }

    /// The one chronological timeline, decorated with just enough grouping to
    /// render competing recognition passes honestly: a contiguous run of rows
    /// whose recorded time windows overlap becomes one group, and a row whose
    /// words also appear verbatim in another pass inside that run is marked
    /// bilingual.
    ///
    /// Guarantees (deliberate):
    /// - Every segment of every pass appears exactly once, in
    ///   `chronologicalSegments` order. Nothing is merged, re-ranked, or
    ///   hidden; row ids stay the stable citation ids.
    /// - Overlap is computed from recorded stamps only: a row's window is
    ///   `[timing.start, timing.end ?? timing.start]`. A line with no parsed
    ///   stamp starts its own single-row group and never extends anyone's
    ///   window, so an untimed line keeps its honest place instead of
    ///   borrowing a time it never had.
    /// - Two passes are never described as two speakers: the group facts are
    ///   locales, not people.
    var timelineRows: [TranscriptTimelineRow] {
        timelineRows(from: segments)
    }

    func timelineRows(from sourceSegments: [TranscriptSegment]) -> [TranscriptTimelineRow] {
        let segments = chronologicalSegments(from: sourceSegments)
        guard !segments.isEmpty else { return [] }

        func timeWindow(_ segment: TranscriptSegment) -> (start: Double, end: Double)? {
            guard let timing = segment.timing else { return nil }
            let end = timing.end.map { max($0, timing.start) } ?? timing.start
            return (timing.start, end)
        }

        // Greedy, deterministic grouping over the already-ordered timeline:
        // a row joins the open group when its recorded start falls at or
        // before the group's latest recorded end. An untimed row ends the
        // group and is a group of its own (-infinity end).
        var groups: [[Int]] = []
        var groupEnds: [Double] = []
        for (position, segment) in segments.enumerated() {
            if let window = timeWindow(segment),
               let lastEnd = groupEnds.last,
               window.start <= lastEnd {
                groups[groups.count - 1].append(position)
                groupEnds[groupEnds.count - 1] = max(lastEnd, window.end)
            } else {
                groups.append([position])
                groupEnds.append(timeWindow(segment)?.end ?? -Double.infinity)
            }
        }

        // Group-local facts: the pass locales present, and for each text key
        // the set of passes that produced it (bilingual = more than one).
        struct GroupFacts {
            var locales: [String] = []
            var localesByKey: [String: Set<String>] = [:]
        }
        var facts: [GroupFacts] = groups.map { _ in GroupFacts() }
        var groupOfPosition: [Int] = []
        for (groupIndex, members) in groups.enumerated() {
            for position in members {
                let segment = segments[position]
                groupOfPosition.append(groupIndex)
                if !facts[groupIndex].locales.contains(segment.locale) {
                    facts[groupIndex].locales.append(segment.locale)
                }
                let key = Self.duplicateKey(segment.text)
                guard !key.isEmpty else { continue }
                facts[groupIndex].localesByKey[key, default: []].insert(segment.locale)
            }
        }

        return segments.enumerated().map { position, segment in
            let groupIndex = groupOfPosition[position]
            let group = facts[groupIndex]
            let key = Self.duplicateKey(segment.text)
            return TranscriptTimelineRow(
                segment: segment,
                position: position,
                groupIndex: groupIndex,
                startsGroup: groups[groupIndex].first == position,
                groupLocales: group.locales,
                isBilingual: (group.localesByKey[key]?.count ?? 0) > 1
            )
        }
    }
}

/// One rendered row of a meeting's single transcript timeline.
///
/// `chronologicalSegments` already interleaves every recognition pass by time,
/// then pass, then line. This type adds presentation facts only:
/// - `groupIndex` / `startsGroup` identify a contiguous run of rows whose
///   recorded time windows overlap, so that run can be shown together with a
///   locale badge per row and one caption for the run, instead of as separate
///   language blocks.
/// - `groupLocales` lists the passes contributing to that run — never people.
/// - `isBilingual` marks a row whose words also appear verbatim in another
///   pass in the same run. Both rows are still rendered: each is a stable
///   citation anchor, and no content is dropped.
struct TranscriptTimelineRow: Identifiable, Equatable, Sendable {
    let segment: TranscriptSegment
    /// 0-based position in the meeting's whole timeline.
    let position: Int
    /// Index of the overlap group this row belongs to (itself for a lone row).
    let groupIndex: Int
    /// Whether this row opens its group, i.e. where the group caption belongs.
    let startsGroup: Bool
    /// Distinct pass locales in this group, in first-seen timeline order.
    let groupLocales: [String]
    let isBilingual: Bool

    /// Stable citation id of the underlying segment.
    var id: String { segment.id }

    /// More than one recognition pass covers this moment.
    var isOverlapping: Bool { groupLocales.count > 1 }
}

// MARK: - Personal vocabulary and aliases (Gate 2, U2)

/// One personal-vocabulary entry: a spelling a recognizer tends to produce
/// (`alias`) and the spelling the founder considers correct (`canonical`).
/// A plain extra term — a product, a place, a Singlish particle — is stored
/// with `alias == canonical`, so one shape covers both "alias → canonical"
/// and "extra vocabulary".
///
/// Vocabulary is search-only by construction: stored transcripts and notes are
/// never rewritten, no segment text or id changes, and an entry cannot alter
/// what a meeting recorded. It is a matching aid, not a correction.
struct VocabularyEntry: Codable, Equatable, Sendable, Identifiable {
    var alias: String
    var canonical: String

    /// Stable identity for list editing: the two normalized spellings.
    var id: String { "\(Self.key(alias))\u{1F}\(Self.key(canonical))" }

    /// Normalized, lowercased matching key; "" for a blank spelling.
    static func key(_ raw: String) -> String {
        PersonalVocabulary.normalized(raw)?.lowercased() ?? ""
    }

    /// Whether this entry is a plain extra term (no distinct canonical).
    var isPlainTerm: Bool { Self.key(alias) == Self.key(canonical) }
}

/// Deterministic, offline normalization for personal vocabulary. Pure
/// Foundation: no store, no UI, no network.
enum PersonalVocabulary {
    /// Longest accepted spelling, in characters; longer input is truncated
    /// rather than rejected so a paste never silently disappears.
    static let maxTermLength = 64

    /// Trimmed, whitespace-collapsed spelling capped at `maxTermLength`; nil
    /// when nothing is left. Never applied to stored transcript text.
    static func normalized(_ raw: String) -> String? {
        let collapsed = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let capped = String(collapsed.prefix(maxTermLength)).trimmingCharacters(in: .whitespaces)
        return capped.isEmpty ? nil : capped
    }

    /// The persisted list without blank entries, deduplicated by normalized
    /// (alias, canonical) pair and kept in insertion order (first spelling
    /// wins). A blank canonical falls back to the alias, which is how a plain
    /// extra term is stored. If the same alias was somehow stored twice with
    /// different canonicals, the first entry is kept and the later one dropped
    /// — one alias has one meaning, so resolution never has to choose.
    static func sanitized(_ entries: [VocabularyEntry]) -> [VocabularyEntry] {
        var result: [VocabularyEntry] = []
        var seenPairs = Set<String>()
        var aliasOwner: [String: String] = [:]
        for entry in entries {
            guard let alias = normalized(entry.alias) else { continue }
            let canonical = normalized(entry.canonical) ?? alias
            let aliasKey = alias.lowercased()
            let canonicalKey = canonical.lowercased()
            guard aliasOwner[aliasKey] == nil else { continue }
            let pair = "\(aliasKey)\u{1F}\(canonicalKey)"
            guard seenPairs.insert(pair).inserted else { continue }
            aliasOwner[aliasKey] = canonicalKey
            result.append(VocabularyEntry(alias: alias, canonical: canonical))
        }
        return result
    }

    /// Lowercased spelling key → the other stored spellings in the same
    /// canonical group, one hop only (no transitive chaining: two aliases that
    /// share a canonical are linked through that canonical, and chained pairs
    /// are not merged). Deterministic: groups follow entry order and each
    /// group lists its spellings in first-seen order with the queried spelling
    /// itself excluded.
    ///
    /// Both directions are covered, because both the alias and the canonical
    /// are keys: searching "Genius" finds a transcript that says "Jenius", and
    /// searching "Jenius" finds one that says "Genius".
    static func equivalents(from entries: [VocabularyEntry]) -> [String: [String]] {
        struct Group {
            var spellings: [String] = []
            var keys: Set<String> = []
        }
        var groups: [Group] = []
        var indexByCanonical: [String: Int] = [:]
        for entry in sanitized(entries) {
            let canonicalKey = entry.canonical.lowercased()
            let groupIndex: Int
            if let existing = indexByCanonical[canonicalKey] {
                groupIndex = existing
            } else {
                indexByCanonical[canonicalKey] = groups.count
                groups.append(Group())
                groupIndex = groups.count - 1
            }
            for spelling in [entry.alias, entry.canonical] {
                let key = spelling.lowercased()
                guard groups[groupIndex].keys.insert(key).inserted else { continue }
                groups[groupIndex].spellings.append(spelling)
            }
        }

        var result: [String: [String]] = [:]
        for group in groups {
            for spelling in group.spellings {
                let key = spelling.lowercased()
                let others = group.spellings.filter { $0.lowercased() != key }
                guard !others.isEmpty else { continue }
                var merged = result[key] ?? []
                for other in others where !merged.contains(other) {
                    merged.append(other)
                }
                result[key] = merged
            }
        }
        return result
    }
}

// MARK: - Speaker naming (Gate 2, slice 2)

extension MeetingRecord {
    /// Whether any confirmed speaker label exists for this meeting.
    var hasSpeakerNames: Bool {
        (speakerNames ?? [:]).values.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Rebuilds every person reference from the current transcript and
    /// confirmed speaker labels. This is the correction/deletion hook: a
    /// corrected line that no longer contains a name drops that mention's
    /// citation, and a name whose last citation disappeared drops its whole
    /// reference (no unsourced names). Deterministic, so surviving
    /// references keep their ids and a later confirm step can rely on them.
    ///
    /// The Knowledge Map (next slice) should read
    /// `personReferences` filtered to references whose `evidenceSegmentIDs`
    /// still resolve, and remove an entry when none do — e.g. after a
    /// meeting is deleted, since references never outlive their meeting.
    func refreshingPersonReferences(afterTranscriptCorrection: Bool = false) -> [PersonReference]? {
        var references = PersonReferenceDerivation.derive(from: self, includeMentions: false)
        let namedSpeakers = Set(references.map { $0.displayName.lowercased() })
        for var suggestion in personReferences ?? [] where suggestion.relation != .saidBy {
            guard !namedSpeakers.contains(suggestion.displayName.lowercased()) else { continue }
            suggestion.evidenceSegmentIDs = personReferenceCitations(suggestion).filter {
                PersonReferenceDerivation.citedName(suggestion.displayName, in: $0.text) != nil
            }.map(\.id)
            guard !suggestion.evidenceSegmentIDs.isEmpty else { continue }
            if afterTranscriptCorrection || suggestion.suggestedSpeakerOrdinal.flatMap({ speakerNames?[$0] }) != nil {
                suggestion.suggestedSpeakerOrdinal = nil
            }
            references.append(suggestion)
        }
        return references.isEmpty ? nil : references
    }

    /// The cited transcript lines of one person reference, in timeline
    /// order. Empty when every cited segment was removed by a correction;
    /// callers treat that reference as stale rather than showing an
    /// unsourced name.
    func personReferenceCitations(_ reference: PersonReference) -> [TranscriptSegment] {
        let cited = Set(reference.evidenceSegmentIDs)
        return chronologicalSegments.filter { cited.contains($0.id) }
    }

    /// Whether this reference still cites at least one existing segment.
    func isStalePersonReference(_ reference: PersonReference) -> Bool {
        personReferenceCitations(reference).isEmpty
    }
}

