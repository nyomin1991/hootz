import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

// Pure, deterministic bilingual retrieval over the shared beta memory
// contracts (MemoryLink, MeetingRecord with corrected `segments`, NoteRecord).
// This file is Foundation only: no store, session, or UI dependencies, so it
// can also be exercised by host-side checks.

// MARK: - Search hit

/// What a retrieval row actually is. Transcript rows are recorded speech,
/// note rows are written notes, and fact rows are derived, reviewable memory
/// entries with their own provenance. Keeping the three kinds explicit means a
/// fact linked to a meeting is never mistaken for a transcript line or a note.
enum SearchHitKind: String, Equatable, Sendable {
    case transcript
    case note
    case fact
    /// A reviewable action item stored on a meeting record (Gate 4 recall).
    /// Derived from the cited transcript line, never recorded speech itself.
    case task
}

/// Provenance and review metadata carried by a memory-fact search hit.
struct FactHitInfo: Equatable, Sendable {
    let id: UUID
    let category: MemoryFactCategory
    let state: MemoryFactReviewState
    /// Where the fact was read from: record link plus, when known, the exact
    /// transcript segment id (`"locale:lineIndex"`). Nil only for a manual
    /// fact typed outside any record.
    let provenance: MemoryFactSource?
    /// Title of the linked record at retrieval time; nil when the fact has no
    /// linked record.
    let sourceTitle: String?
    /// The exact quoted span stored on the fact, if any.
    let evidence: String?
    /// Whether the provenance still resolves and still carries `evidence`. An
    /// unsourced manual fact has nothing to go stale and reads as current.
    let provenanceIsCurrent: Bool
}

/// Provenance and review metadata carried by an action-item search hit.
/// Kept separate from `FactHitInfo` so a task is never mistaken for a memory
/// fact or a transcript line.
struct TaskHitInfo: Equatable, Sendable {
    let id: UUID
    let owner: String?
    let due: String?
    let confirmed: Bool
    let completed: Bool
    let evidence: String
    let sourceText: String
    /// True when the cited segment still exists and its text still equals the
    /// line the item was read from.
    let provenanceIsCurrent: Bool
    /// Non-nil only for downstream-Ask evidence mapped from a reconciled
    /// `DownstreamOccurrence`. Holds the closed state token verbatim
    /// (pending/open/blocked/done/cancelled/decided); nil for ordinary
    /// meeting action items.
    let downstreamState: String?
    /// Stable occurrence id for downstream-Ask evidence; nil otherwise.
    let downstreamOccurrenceID: UUID?

    init(
        id: UUID,
        owner: String?,
        due: String?,
        confirmed: Bool,
        completed: Bool,
        evidence: String,
        sourceText: String,
        provenanceIsCurrent: Bool,
        downstreamState: String? = nil,
        downstreamOccurrenceID: UUID? = nil
    ) {
        self.id = id
        self.owner = owner
        self.due = due
        self.confirmed = confirmed
        self.completed = completed
        self.evidence = evidence
        self.sourceText = sourceText
        self.provenanceIsCurrent = provenanceIsCurrent
        self.downstreamState = downstreamState
        self.downstreamOccurrenceID = downstreamOccurrenceID
    }

    var isDownstream: Bool { downstreamState != nil }
}

/// One retrieval result: a transcript segment, a whole-meeting title match,
/// a note, a reviewable memory fact, or an action item.
///
/// Transcript hits carry `segmentID`, `locale`, and the segment's transcript
/// `timestamp`. Note hits carry `segmentID == nil`, `locale == nil`, and the
/// note's last-modified date as `timestamp`. Fact hits carry `.fact` kind plus
/// `FactHitInfo` provenance and review state, and are always distinct from
/// both recorded speech and notes. For a fact hit, `fact?.provenance` is the
/// authoritative source; an unsourced manual fact uses a placeholder `source`
/// only to keep `Identifiable` and must not be opened as a record.
struct SearchHit: Identifiable, Equatable, Sendable {
    let source: MemoryLink
    let segmentID: String?
    let title: String
    let text: String
    let timestamp: String?
    let locale: String?
    /// Explicit row kind. Old call sites that only passed `source` keep their
    /// previous classification through the initializer default.
    let kind: SearchHitKind
    /// Fact metadata; non-nil exactly for `.fact` hits.
    let fact: FactHitInfo?
    /// Action-item metadata; non-nil exactly for `.task` hits.
    let task: TaskHitInfo?

    var id: String {
        if let fact { return "fact:\(fact.id.uuidString)" }
        if let task { return "task:\(task.id.uuidString)" }
        return "\(String(describing: source.kind)):\(source.id.uuidString):\(segmentID ?? "record")"
    }

    var isTranscript: Bool { kind == .transcript }
    var isNote: Bool { kind == .note }
    var isFact: Bool { kind == .fact }
    var isTask: Bool { kind == .task }

    init(
        source: MemoryLink,
        segmentID: String?,
        title: String,
        text: String,
        timestamp: String?,
        locale: String?,
        kind: SearchHitKind? = nil,
        fact: FactHitInfo? = nil,
        task: TaskHitInfo? = nil
    ) {
        self.source = source
        self.segmentID = segmentID
        self.title = title
        self.text = text
        self.timestamp = timestamp
        self.locale = locale
        self.kind = kind ?? (source.kind == .meeting ? .transcript : .note)
        self.fact = fact
        self.task = task
    }

    static func == (lhs: SearchHit, rhs: SearchHit) -> Bool {
        lhs.source.id == rhs.source.id
            && Self.sameKind(lhs.source.kind, rhs.source.kind)
            && lhs.kind == rhs.kind
            && lhs.fact == rhs.fact
            && lhs.task == rhs.task
            && lhs.segmentID == rhs.segmentID
            && lhs.title == rhs.title
            && lhs.text == rhs.text
            && lhs.timestamp == rhs.timestamp
            && lhs.locale == rhs.locale
    }

    private static func sameKind(_ lhs: MemoryKind, _ rhs: MemoryKind) -> Bool {
        switch (lhs, rhs) {
        case (.meeting, .meeting), (.note, .note): return true
        default: return false
        }
    }
}

// MARK: - Ask evidence

/// Numbered transcript evidence handed to the on-device model for one Ask.
/// `sourceText` is the exact quoted segment text captured when the question was
/// asked; it exists only to detect later edits or deletions and is never
/// persisted. Notes and memory facts are never included, so nothing here is
/// labeled recorded evidence unless it is a transcript segment.
struct AskEvidence: Identifiable, Equatable, Sendable {
    let number: Int
    let hit: SearchHit
    let sourceText: String
    /// When this passage happened, using the same occurrence rule as date
    /// search. Used only to order conflicting accounts and later changes;
    /// never persisted.
    let occurredAt: Date?

    var id: Int { number }

    init(number: Int, hit: SearchHit, sourceText: String, occurredAt: Date? = nil) {
        self.number = number
        self.hit = hit
        self.sourceText = sourceText
        self.occurredAt = occurredAt
    }

    /// Text used for claim-grounding checks. A downstream occurrence keeps
    /// the verbatim subject in `sourceText`; its reconciled state token is
    /// authoritative metadata, so it joins the grounding quote without
    /// rewriting the subject.
    var groundingText: String {
        guard let state = hit.task?.downstreamState else { return sourceText }
        return "\(sourceText) — \(state)"
    }
}

// MARK: - Parsed model answer

/// One material claim split out of a model answer, with the evidence numbers
/// it cited and whether its words are supported by those cited quotes.
struct AnswerClaim: Equatable, Sendable {
    let text: String
    let citations: [Int]
    let isSupported: Bool
}

/// A conflict or later change between cited evidence passages.
struct AnswerConflict: Equatable, Hashable, Sendable {
    enum Kind: String, Equatable, Hashable, Sendable {
        case conflictingAccounts
        case laterChange
    }

    /// Evidence number of the earlier account.
    let earlier: Int
    /// Evidence number of the later account.
    let later: Int
    let kind: Kind
    let earlierTitle: String
    let laterTitle: String
    let reason: String

    /// One-line, user-facing notice that surfaces both sides instead of
    /// hiding one of them.
    var notice: String {
        switch kind {
        case .laterChange:
            return "Evidence [\(earlier)] is changed by the later evidence [\(later)]. Both are shown so the change is not hidden."
        case .conflictingAccounts:
            return "Evidence [\(earlier)] and [\(later)] give conflicting accounts. Both are shown."
        }
    }
}

/// A parsed, claim-validated model response.
///
/// `citations` are 1-based evidence numbers that existed when the answer was
/// parsed; `claims` records the per-claim citation and support verdict;
/// `conflicts` surfaces incompatible accounts or later reversals among the
/// evidence; `abstained` marks an explicit refusal or a response that could
/// not be supported claim-by-claim. `abstentionReason` says which check
/// triggered the abstention.
struct ParsedAnswer: Equatable, Sendable {
    enum AbstentionReason: String, Equatable, Sendable {
        case modelDeclined
        case noEvidence
        case missingClaimCitation
        case unsupportedClaim
    }

    let text: String
    let citations: [Int]
    let abstained: Bool
    let claims: [AnswerClaim]
    let conflicts: [AnswerConflict]
    let abstentionReason: AbstentionReason?

    init(
        text: String,
        citations: [Int],
        abstained: Bool,
        claims: [AnswerClaim] = [],
        conflicts: [AnswerConflict] = [],
        abstentionReason: AbstentionReason? = nil
    ) {
        self.text = text
        self.citations = citations
        self.abstained = abstained
        self.claims = claims
        self.conflicts = conflicts
        self.abstentionReason = abstentionReason
    }
}

// MARK: - Off-main retrieval inputs (Build 33, A3)

/// Immutable, value-typed inputs for one retrieval pass. Handing this to a
/// worker never exposes the store, a probe, or UI state; the arrays are
/// copy-on-write snapshots of the library at the moment they were read.
struct SearchSnapshot: Sendable {
    let meetings: [MeetingRecord]
    let notes: [NoteRecord]
    let vocabulary: [VocabularyEntry]
    /// Reviewable memory facts carried into the same off-main retrieval pass.
    /// Defaults to empty so callers that predate facts keep their exact
    /// behaviour.
    let facts: [MemoryFact]

    init(
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        vocabulary: [VocabularyEntry] = [],
        facts: [MemoryFact] = []
    ) {
        self.meetings = meetings
        self.notes = notes
        self.vocabulary = vocabulary
        self.facts = facts
    }

    /// Pure off-main retrieval: ranked keyword hits plus, when keywords matched
    /// nothing inside an active filter, the filtered browse rows the UI shows
    /// as its fallback. Cooperative cancellation is checked between records;
    /// a cancelled call returns an empty outcome that callers must not
    /// publish. The result is identical to calling `MemorySearch.hits` (and
    /// `browsing` for the fallback) directly with the same inputs.
    func outcome(query: String, filters: SearchFilters, limit: Int = 12) -> SearchOutcome {
        if Task.isCancelled { return SearchOutcome(hits: [], browseHits: []) }
        let hits = MemorySearch.hits(
            query: query,
            meetings: meetings,
            notes: notes,
            limit: limit,
            vocabulary: vocabulary,
            filters: filters,
            facts: facts
        )
        if Task.isCancelled { return SearchOutcome(hits: [], browseHits: []) }
        let browseHits: [SearchHit]
        if filters.isEmpty || !hits.isEmpty {
            // The in-filter fallback is only shown when keywords matched
            // nothing inside an active filter; skip that pass otherwise.
            browseHits = []
        } else {
            browseHits = MemorySearch.browsing(
                meetings: meetings,
                notes: notes,
                limit: limit,
                vocabulary: vocabulary,
                filters: filters,
                facts: facts
            )
        }
        if Task.isCancelled { return SearchOutcome(hits: [], browseHits: []) }
        return SearchOutcome(hits: hits, browseHits: browseHits)
    }

    /// Off-main natural-language Ask retrieval over the same immutable
    /// snapshot, using the shared indexed retrieval (exact terms, aliases,
    /// interpreted date/people/scope constraints and the on-device multilingual
    /// concept route). A cancelled call returns an empty outcome callers must
    /// not publish. Pure: identical inputs produce identical outcomes.
    func askOutcome(
        question: String,
        filters: SearchFilters = .none,
        scope: ChatScope? = nil,
        priorContext: String? = nil,
        vocabulary: [VocabularyEntry]? = nil,
        interpretDateInQuestion: Bool = true,
        preparedIndex: PreparedAskIndex? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> AskRetrievalOutcome {
        if Task.isCancelled { return AskRetrievalOutcome.empty(question: question) }
        let outcome = MemorySearch.askRetrieval(
            question: question,
            meetings: meetings,
            notes: notes,
            vocabulary: vocabulary ?? self.vocabulary,
            filters: filters,
            scope: scope,
            priorContext: priorContext,
            facts: facts,
            interpretDateInQuestion: interpretDateInQuestion,
            preparedIndex: preparedIndex,
            now: now,
            calendar: calendar
        )
        if Task.isCancelled { return AskRetrievalOutcome.empty(question: question) }
        return outcome
    }
}

/// Both row sets produced from one snapshot and one filter set.
struct SearchOutcome: Equatable, Sendable {
    let hits: [SearchHit]
    let browseHits: [SearchHit]
}

/// Everything a retrieval result depends on. A view can key its search task
/// on this value and certify a cached result before reusing it elsewhere (for
/// example, to build Ask evidence): equality means the same interpreted query,
/// the same filters and the same library contents.
struct SearchRequest: Equatable, Sendable {
    let query: String
    let filters: SearchFilters
    let libraryRevision: UInt64
}

// MARK: - Natural-language Ask (shared index, on-device meaning route)

/// What kind of request the Ask intent router recognized before any
/// retrieval. Greetings are answered directly and never touch the library;
/// personal questions call capped retrievals over the shared index.
enum AskIntent: String, Equatable, Sendable {
    case greeting
    case tasks
    case notes
    case memories
    case recall
}

/// An honest description of the local meaning route that actually ran. The
/// route is a deterministic multilingual concept lexicon (no model weights,
/// no network, no asset download); words outside it rely on exact/stem
/// matching, which `usedFallback` and `summary` say out loud.
struct AskMeaningCoverage: Equatable, Sendable {
    let routeName: String
    let languages: [String]
    let conceptCount: Int
    /// Human labels of the concepts the question matched, in lexicon order.
    let matchedConcepts: [String]
    /// True when the question carried content words but none mapped to a
    /// lexicon concept, so retrieval used only exact/stem matching.
    let usedFallback: Bool
    /// True when at least one retrieved passage matched through a concept the
    /// question did not literally contain (synonym or cross-language).
    let matchedAcrossMeaning: Bool
    /// What the optional same-language Apple `NLEmbedding` sentence-distance
    /// reranker actually did for this question (available/unavailable,
    /// language, how many candidates were compared/boosted). Never claims
    /// cross-language embedding support: NLEmbedding sentence models are
    /// language-specific and are only compared within the question's language.
    let semanticRerank: String

    var summary: String {
        let matched: String
        if matchedConcepts.isEmpty {
            matched = "no lexicon concept matched; exact word matching only"
        } else {
            matched = "matched \(matchedConcepts.joined(separator: ", "))"
        }
        let fallback = usedFallback ? " · lexical fallback for unmatched words" : ""
        let semantic = semanticRerank.isEmpty ? "" : " · \(semanticRerank)"
        return "\(routeName) (\(languages.joined(separator: "/")), \(conceptCount) concepts): \(matched)\(fallback)\(semantic)"
    }
}

/// What Ask understood from one question before retrieval: the effective
/// query after a follow-up is resolved, the interpreted date/people/alias
/// constraints, exact phrases/codes that must be respected, the intent, and
/// the coverage of the on-device meaning route.
struct AskInterpretation: Equatable, Sendable {
    let question: String
    let effectiveQuery: String
    let intent: AskIntent
    let dateRange: SearchDateRange?
    let datePhrase: String?
    let dateInheritedFromFollowUp: Bool
    let people: [String]
    let peopleInheritedFromFollowUp: Bool
    let projectAliases: [String]
    let followUpUsed: Bool
    let inheritedAnchors: [String]
    let exactPhrases: [String]
    let scopeLabel: String?
    let meaning: AskMeaningCoverage
}

/// One natural-language Ask retrieval pass: interpreted question, bounded
/// evidence (chronologically numbered, transcripts plus truthful notes,
/// reviewable memories and action items), ranked results for display, and an
/// optional direct reply for greetings.
struct AskRetrievalOutcome: Equatable, Sendable {
    let interpretation: AskInterpretation
    let evidence: [AskEvidence]
    let results: [SearchHit]
    let directReply: String?

    static func empty(question: String) -> AskRetrievalOutcome {
        let coverage = AskMeaningCoverage(
            routeName: "On-device concept lexicon",
            languages: AskMeaningLexicon.languages,
            conceptCount: AskMeaningLexicon.entries.count,
            matchedConcepts: [],
            usedFallback: false,
            matchedAcrossMeaning: false,
            semanticRerank: "NLEmbedding not used"
        )
        let interpretation = AskInterpretation(
            question: question,
            effectiveQuery: question,
            intent: .recall,
            dateRange: nil,
            datePhrase: nil,
            dateInheritedFromFollowUp: false,
            people: [],
            peopleInheritedFromFollowUp: false,
            projectAliases: [],
            followUpUsed: false,
            inheritedAnchors: [],
            exactPhrases: [],
            scopeLabel: nil,
            meaning: coverage
        )
        return AskRetrievalOutcome(interpretation: interpretation, evidence: [], results: [], directReply: nil)
    }
}

// MARK: - Memory search

/// Deterministic English/Mandarin retrieval plus the pure Ask helpers
/// (evidence snapshotting, prompt building, answer parsing, staleness
/// validation). Same inputs always produce the same output.
enum MemorySearch {
    /// How many transcript segments may be given to the model as evidence.
    static let evidenceLimit = 8

    // Scoring: exact titles and contiguous phrases outrank scattered terms.
    private static let phraseBonus = 40
    /// A phrase matched through a personal-vocabulary equivalent (alias →
    /// canonical or back) ranks just below the literal phrase, so a
    /// user-declared synonym never outranks words actually spoken.
    private static let vocabularyPhraseBonus = 34
    private static let termBoundaryBonus = 8
    private static let termSubstringBonus = 5
    private static let allTermsBonus = 12
    private static let partialTermsBonus = 5
    private static let titlePhraseBonus = 20
    private static let titleVocabularyPhraseBonus = 16
    private static let titleExactBonus = 60
    private static let titleTermBonus = 3
    private static let recordBaseBonus = 25

    private static let termPunctuation = CharacterSet(charactersIn: ".!?,;:'\"()[]{}<>*_~·—–|-…。“”‘’！？；：，（）【】《》")

    private static let englishStopwords: Set<String> = [
        "the", "a", "an", "and", "or", "of", "to", "in", "on", "at", "by",
        "for", "with", "from", "as", "is", "are", "was", "were", "be", "been",
        "being", "it", "its", "this", "that", "these", "those", "did", "do",
        "does", "done", "what", "when", "where", "which", "who", "whom", "why",
        "how", "we", "our", "us", "you", "your", "i", "me", "my"
    ]

    private struct Term {
        let value: String
        /// Personal-vocabulary spellings that mean the same thing, in stored
        /// order. Empty for a term the vocabulary does not mention, so scoring
        /// is unchanged when the list is empty.
        let variants: [String]
    }

    private struct Candidate {
        let hit: SearchHit
        let score: Int
        let order: Int
        let lineIndex: Int
    }

    // MARK: Retrieval

    /// Ranked, unique hits across corrected transcript segments, notes and
    /// reviewable memory facts. Empty, whitespace-only, or unmatchable queries
    /// return an empty array. Ties break deterministically: input order (the
    /// caller's array order), then segment line index, then the hit's stable
    /// identity.
    ///
    /// `vocabulary` is the user's offline alias list. It only widens *matching*
    /// (aliases and canonicals match each other, case-insensitively, in stored
    /// text and titles): stored text is never rewritten, and an empty list
    /// reproduces the previous ranking exactly.
    ///
    /// `filters` adds the interpreted date window, source-type choice and
    /// people/alias constraint (Gate 4, R1). It is additive: the default
    /// `.none` reproduces the previous results byte for byte. Date filtering
    /// uses when a meeting or a passage *happened* (`createdAt` + recorded
    /// segment start), never when it was processed, and a query that becomes
    /// nothing but a date ("what did I discuss last week") lists the records
    /// that occurred in that window instead of returning nothing.
    ///
    /// `facts` adds reviewable memory facts (Gate 3 M6 / Gate 4 R2). Rejected
    /// facts are never returned; suggested and confirmed facts are returned as
    /// `.fact` hits carrying their review state and provenance. Because the
    /// existing source filter has only Everything / Meetings / Notes, facts
    /// appear under `.all` and are never silently relabeled as meetings or
    /// notes. Facts linked to a record inherit that record's occurrence date
    /// and people match; an unsourced manual fact uses its own updated date
    /// and its text alone. The default empty list preserves old results.
    static func hits(
        query: String,
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        limit: Int = 12,
        vocabulary: [VocabularyEntry] = [],
        filters: SearchFilters = .none,
        facts: [MemoryFact] = []
    ) -> [SearchHit] {
        let phrase = normalizedPhrase(query)
        let equivalents = PersonalVocabulary.equivalents(from: vocabulary)
        let extraPhrases = phraseKeyVariants(for: phrase, equivalents: equivalents)
        let queryTerms = terms(in: query, equivalents: equivalents)
        guard limit > 0 else { return [] }

        let range = filters.dateRange
        let people = filters.searchablePeople

        // No keywords left: the query was only a date and/or a person, so a
        // filtered browse of that window is the honest answer instead of an
        // empty list.
        if phrase.isEmpty, queryTerms.isEmpty {
            guard range != nil || !people.isEmpty else { return [] }
            return browseHits(
                meetings: meetings,
                notes: notes,
                facts: facts,
                limit: limit,
                filters: filters,
                vocabulary: vocabulary
            )
        }

        var candidates: [Candidate] = []
        var order = 0

        for meeting in meetings {
            guard filters.sources.includesMeetings else { break }
            if Task.isCancelled { return [] }
            if !people.isEmpty,
               !SearchPeopleMatcher.meetingMatches(meeting, names: people, vocabulary: vocabulary) {
                order += 1
                continue
            }
            let titleMatchScore = titleScore(for: meeting.title, phrase: phrase, extraPhrases: extraPhrases, terms: queryTerms)
            var matchedSegment = false
            for segment in meeting.segments {
                if let range,
                   !SearchOccurrence.segment(segment, in: meeting, isIn: range) {
                    continue
                }
                let segmentScore = textScore(for: segment.text, phrase: phrase, extraPhrases: extraPhrases, terms: queryTerms)
                guard segmentScore > 0 else { continue }
                matchedSegment = true
                let hit = SearchHit(
                    source: MemoryLink(kind: .meeting, id: meeting.id),
                    segmentID: segment.id,
                    title: meeting.title,
                    text: excerpt(from: segment.text, matching: phrase, extraPhrases: extraPhrases, terms: queryTerms),
                    timestamp: segment.timestamp,
                    locale: segment.locale
                )
                candidates.append(Candidate(hit: hit, score: segmentScore + titleMatchScore, order: order, lineIndex: segment.lineIndex))
            }
            // Title-only match: keep the meeting reachable without pretending
            // any particular segment matched.
            if !matchedSegment, titleMatchScore > 0,
               range.map({ SearchOccurrence.meetingTouches(meeting, range: $0) }) ?? true {
                let context = meeting.segments.first(where: { !$0.text.isEmpty })?.text ?? ""
                let hit = SearchHit(
                    source: MemoryLink(kind: .meeting, id: meeting.id),
                    segmentID: nil,
                    title: meeting.title,
                    text: excerpt(from: context, matching: "", extraPhrases: [], terms: []),
                    timestamp: nil,
                    locale: nil
                )
                candidates.append(Candidate(hit: hit, score: recordBaseBonus + titleMatchScore, order: order, lineIndex: 0))
            }
            order += 1
        }

        if filters.sources.includesNotes {
            for note in notes {
                if Task.isCancelled { return [] }
                if let range, !range.contains(note.modifiedAt) { continue }
                if !people.isEmpty,
                   !SearchPeopleMatcher.noteMatches(note, names: people, meetings: meetings, vocabulary: vocabulary) {
                    continue
                }
                let titleMatchScore = titleScore(for: note.title, phrase: phrase, extraPhrases: extraPhrases, terms: queryTerms)
                let bodyScore = textScore(for: note.body, phrase: phrase, extraPhrases: extraPhrases, terms: queryTerms)
                guard titleMatchScore > 0 || bodyScore > 0 else { continue }
                let hit = SearchHit(
                    source: MemoryLink(kind: .note, id: note.id),
                    segmentID: nil,
                    title: note.title,
                    text: excerpt(from: note.body, matching: phrase, extraPhrases: extraPhrases, terms: queryTerms),
                    timestamp: note.modifiedAt.formatted(date: .abbreviated, time: .shortened),
                    locale: nil
                )
                candidates.append(Candidate(hit: hit, score: titleMatchScore + bodyScore, order: order, lineIndex: 0))
                order += 1
            }
        }

        // Reviewable memory facts are searchable derived entries, never
        // recorded speech. `.all` is the only existing source filter that names
        // everything, so facts are returned only there; they keep their own
        // `.fact` kind and provenance on the hit.
        if filters.sources == .all, !facts.isEmpty {
            for fact in facts {
                if Task.isCancelled { return [] }
                guard fact.state != .rejected else { continue }
                let text = fact.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if !people.isEmpty,
                   !factMatchesPeople(fact, names: people, meetings: meetings, notes: notes, vocabulary: vocabulary) {
                    continue
                }
                if let range {
                    guard let occurred = factOccurrence(fact, meetings: meetings, notes: notes),
                          range.contains(occurred)
                    else { continue }
                }
                let factScore = textScore(for: text, phrase: phrase, extraPhrases: extraPhrases, terms: queryTerms)
                guard factScore > 0 else { continue }
                let hit = factHit(for: fact, text: text, meetings: meetings, notes: notes, phrase: phrase, extraPhrases: extraPhrases, terms: queryTerms)
                candidates.append(Candidate(hit: hit, score: factScore, order: order, lineIndex: 0))
                order += 1
            }
        }

        candidates.sort { left, right in
            if left.score != right.score { return left.score > right.score }
            if left.order != right.order { return left.order < right.order }
            if left.lineIndex != right.lineIndex { return left.lineIndex < right.lineIndex }
            return left.hit.id < right.hit.id
        }

        return candidates.prefix(limit).map(\.hit)
    }

    /// Filtered browse over the records that satisfy the active filters,
    /// ignoring keywords entirely. Used for a query that is nothing but a date
    /// or a person ("what happened last week"), and by the UI as an honest
    /// "in this range" list when keywords found nothing inside an active
    /// filter. Every hit is a real stored record; nothing is invented.
    static func browsing(
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        limit: Int = 12,
        vocabulary: [VocabularyEntry] = [],
        filters: SearchFilters = .none,
        facts: [MemoryFact] = []
    ) -> [SearchHit] {
        guard limit > 0 else { return [] }
        return browseHits(
            meetings: meetings,
            notes: notes,
            facts: facts,
            limit: limit,
            filters: filters,
            vocabulary: vocabulary
        )
    }

    /// Records that satisfy the active filters when the query carries no
    /// keywords of its own — "what did I discuss last week" after the date
    /// phrase has been removed. Meetings are listed newest first, then notes
    /// newest first, then reviewable facts newest first; every returned hit is
    /// a real stored record, so nothing is invented to fill the list.
    private static func browseHits(
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        facts: [MemoryFact],
        limit: Int,
        filters: SearchFilters,
        vocabulary: [VocabularyEntry]
    ) -> [SearchHit] {
        let people = filters.searchablePeople
        let range = filters.dateRange
        var hits: [SearchHit] = []

        if filters.sources.includesMeetings {
            if Task.isCancelled { return [] }
            let eligible = meetings
                .filter { meeting in
                    guard people.isEmpty
                        || SearchPeopleMatcher.meetingMatches(meeting, names: people, vocabulary: vocabulary)
                    else { return false }
                    guard let range else { return true }
                    return SearchOccurrence.meetingTouches(meeting, range: range)
                }
                .sorted { left, right in
                    if left.createdAt != right.createdAt { return left.createdAt > right.createdAt }
                    return left.id.uuidString < right.id.uuidString
                }
            for meeting in eligible {
                if Task.isCancelled { return [] }
                guard hits.count < limit else { break }
                let context = meeting.segments.first(where: { !$0.text.isEmpty })?.text ?? ""
                hits.append(SearchHit(
                    source: MemoryLink(kind: .meeting, id: meeting.id),
                    segmentID: nil,
                    title: meeting.title,
                    text: excerpt(from: context, matching: "", extraPhrases: [], terms: []),
                    timestamp: nil,
                    locale: nil
                ))
            }
        }

        if filters.sources.includesNotes, hits.count < limit {
            if Task.isCancelled { return [] }
            let eligible = notes
                .filter { note in
                    guard range.map({ $0.contains(note.modifiedAt) }) ?? true else { return false }
                    guard !people.isEmpty else { return true }
                    return SearchPeopleMatcher.noteMatches(
                        note, names: people, meetings: meetings, vocabulary: vocabulary
                    )
                }
                .sorted { left, right in
                    if left.modifiedAt != right.modifiedAt { return left.modifiedAt > right.modifiedAt }
                    return left.id.uuidString < right.id.uuidString
                }
            for note in eligible {
                if Task.isCancelled { return [] }
                guard hits.count < limit else { break }
                hits.append(SearchHit(
                    source: MemoryLink(kind: .note, id: note.id),
                    segmentID: nil,
                    title: note.title,
                    text: excerpt(from: note.body, matching: "", extraPhrases: [], terms: []),
                    timestamp: note.modifiedAt.formatted(date: .abbreviated, time: .shortened),
                    locale: nil
                ))
            }
        }

        if filters.sources == .all, hits.count < limit, !facts.isEmpty {
            if Task.isCancelled { return [] }
            let eligible = facts
                .filter { fact in
                    guard fact.state != .rejected else { return false }
                    guard !fact.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
                    if !people.isEmpty,
                       !factMatchesPeople(fact, names: people, meetings: meetings, notes: notes, vocabulary: vocabulary) {
                        return false
                    }
                    guard let range else { return true }
                    guard let occurred = factOccurrence(fact, meetings: meetings, notes: notes) else { return false }
                    return range.contains(occurred)
                }
                .sorted { left, right in
                    if left.updatedAt != right.updatedAt { return left.updatedAt > right.updatedAt }
                    return left.id.uuidString < right.id.uuidString
                }
            for fact in eligible {
                if Task.isCancelled { return [] }
                guard hits.count < limit else { break }
                let text = fact.text.trimmingCharacters(in: .whitespacesAndNewlines)
                hits.append(factHit(
                    for: fact,
                    text: text,
                    meetings: meetings,
                    notes: notes,
                    phrase: "",
                    extraPhrases: [],
                    terms: []
                ))
            }
        }

        return hits
    }

    // MARK: Ask evidence

    /// Bounded, numbered transcript evidence for one question, taken from the
    /// ranked hits in order. Note and fact hits are excluded: only corrected
    /// transcript segments are ever handed to the model or shown as recorded
    /// evidence.
    static func evidence(from hits: [SearchHit], meetings: [MeetingRecord], limit: Int = evidenceLimit) -> [AskEvidence] {
        guard limit > 0 else { return [] }
        var used = Set<String>()
        var result: [AskEvidence] = []
        for hit in hits {
            guard result.count < limit else { break }
            guard hit.segmentID != nil, isTranscriptHit(hit), !used.contains(hit.id) else { continue }
            guard let meeting = meetings.first(where: { $0.id == hit.source.id }),
                  let segment = meeting.segments.first(where: { $0.id == hit.segmentID })
            else { continue }
            used.insert(hit.id)
            result.append(AskEvidence(
                number: result.count + 1,
                hit: hit,
                sourceText: segment.text,
                occurredAt: SearchOccurrence.date(of: segment, in: meeting)
            ))
        }
        return result
    }

    static func isTranscriptHit(_ hit: SearchHit) -> Bool {
        hit.kind == .transcript
    }

    // MARK: Downstream Ask evidence

    /// Deterministic question intent used to select reconciled downstream
    /// occurrences. Keyword/state rules only: no model and no embeddings.
    private enum DownstreamQuestionIntent {
        case owe
        case decided
        case changed
        case said
        case done
        case cancelled
        case general
    }

    private static let downstreamChangedWords: Set<String> = [
        "changed", "change", "changes", "changing", "updated", "update", "updates",
        "revised", "revision", "revisions", "superseded", "reversed", "reversal",
        "switched", "switch", "modified", "modify"
    ]
    private static let downstreamDecidedWords: Set<String> = [
        "decide", "decided", "decides", "deciding", "decision", "decisions",
        "agreed", "agree", "agreement", "approved", "approve", "chose", "chosen",
        "settled", "concluded"
    ]
    private static let downstreamOweWords: Set<String> = [
        "owe", "owes", "owed", "open", "opened", "blocked", "pending",
        "unfinished", "outstanding", "todo", "task", "tasks", "commitment",
        "commitments", "assigned"
    ]
    private static let downstreamSaidWords: Set<String> = [
        "said", "say", "says", "told", "tell", "tells", "mentioned", "mention",
        "mentions", "spoke", "spoken", "discussed", "discuss"
    ]
    private static let downstreamDoneWords: Set<String> = [
        "done", "completed", "complete", "finished", "closed"
    ]
    private static let downstreamCancelledWords: Set<String> = [
        "cancelled", "canceled", "cancel", "cancels"
    ]

    private static let downstreamQuestionStopwords: Set<String> = askStopwords.union(askGenericQuestionTokens).union([
        "owe", "owes", "owed", "open", "opened", "blocked", "blocking", "pending",
        "unfinished", "outstanding", "todo", "task", "tasks", "action", "item",
        "items", "commitment", "commitments", "assigned", "changed", "change",
        "changes", "changing", "updated", "update", "updates", "revised",
        "revision", "revisions", "superseded", "reversed", "switched", "modified",
        "decide", "decided", "decides", "deciding", "decision", "decisions",
        "agreed", "agree", "agreement", "approved", "approve", "chose", "chosen",
        "settled", "concluded", "said", "say", "says", "told", "tell", "tells",
        "mentioned", "mention", "mentions", "spoke", "spoken", "discussed",
        "discuss", "done", "completed", "complete", "finished", "closed",
        "cancelled", "canceled", "cancel", "cancels", "still", "status", "state",
        "currently", "now", "latest", "recent", "recently", "new", "since",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
        "sunday", "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
        "week", "weeks", "day", "days", "month", "months", "year", "years"
    ])

    private static func downstreamIntent(for question: String) -> DownstreamQuestionIntent {
        let folded = askFold(question).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty else { return .general }
        let words = Set(askTokens(in: folded).latin)
        func has(_ set: Set<String>) -> Bool { !words.isDisjoint(with: set) }
        func containsCJK(_ phrases: [String]) -> Bool {
            phrases.contains { folded.contains($0) }
        }

        if has(downstreamChangedWords)
            || containsCJK(["改变", "变更", "改了", "改了什么", "有什么变化", "更新", "后来"]) {
            return .changed
        }
        if has(downstreamDecidedWords)
            || containsCJK(["决定", "拍板", "敲定", "定了", "决定了"]) {
            return .decided
        }
        if has(downstreamOweWords)
            || containsCJK(["欠", "待办", "未完成", "阻塞", "还没做", "要做"])
            || askContainsPhrase(folded, "on my plate")
            || askContainsPhrase(folded, "need to do") {
            return .owe
        }
        if has(downstreamSaidWords)
            || containsCJK(["说什么", "说了", "提到", "谁说"]) {
            return .said
        }
        if has(downstreamDoneWords)
            || containsCJK(["完成了", "已做", "做完"]) {
            return .done
        }
        if has(downstreamCancelledWords)
            || containsCJK(["取消"]) {
            return .cancelled
        }
        return .general
    }

    /// Content words left after removing question and state words. Used only
    /// when the question names a person or subject; empty means "no subject
    /// narrowing" for the state-driven intents.
    private static func downstreamContentTerms(for question: String) -> [String] {
        let folded = askFold(question).trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = askTokens(in: folded).latin
        var terms: [String] = []
        for token in tokens where (token.count >= 2 || token.contains(where: \.isNumber)) {
            guard !downstreamQuestionStopwords.contains(token) else { continue }
            guard !terms.contains(token) else { continue }
            terms.append(token)
        }
        return terms
    }

    private static func downstreamStateMatches(
        _ occurrence: DownstreamOccurrence,
        intent: DownstreamQuestionIntent
    ) -> Bool {
        switch intent {
        case .owe:
            return occurrence.state == .pending
                || occurrence.state == .open
                || occurrence.state == .blocked
        case .decided:
            return occurrence.state == .decided
        case .changed:
            return occurrence.state == .done || hasChangeMarker(occurrence.subject)
        case .done:
            return occurrence.state == .done
        case .cancelled:
            return occurrence.state == .cancelled
        case .said, .general:
            return true
        }
    }

    private static func downstreamOccurrenceMatchesTerms(
        _ occurrence: DownstreamOccurrence,
        terms: [String]
    ) -> Bool {
        guard !terms.isEmpty else { return true }
        let haystack = askFold(
            occurrence.subject + " " + (occurrence.confirmedOwner ?? "")
        )
        let tokens = askTokens(in: haystack).latin
        let tokenSet = Set(tokens)
        let stems = Set(tokens.map(askStem))
        for term in terms {
            guard askTokenInSet(term, tokens: tokenSet, stems: stems) else { return false }
        }
        return true
    }

    /// Deterministic selection of reconciled occurrences for a question.
    /// "owe/open/blocked" keeps pending/open/blocked; "decided" keeps decided;
    /// "changed" keeps done plus subjects carrying a change marker; "said"
    /// keeps any state and narrows by subject/owner terms when present.
    private static func matchedDownstreamOccurrences(
        _ occurrences: [DownstreamOccurrence],
        question: String
    ) -> [DownstreamOccurrence] {
        let intent = downstreamIntent(for: question)
        let terms = downstreamContentTerms(for: question)
        var seen = Set<UUID>()
        var selected: [DownstreamOccurrence] = []
        for occurrence in occurrences {
            guard seen.insert(occurrence.id).inserted else { continue }
            guard downstreamStateMatches(occurrence, intent: intent) else { continue }
            switch intent {
            case .said, .general:
                guard !terms.isEmpty,
                      downstreamOccurrenceMatchesTerms(occurrence, terms: terms)
                else { continue }
            case .owe, .decided, .changed, .done, .cancelled:
                if !terms.isEmpty,
                   !downstreamOccurrenceMatchesTerms(occurrence, terms: terms) {
                    continue
                }
            }
            selected.append(occurrence)
        }
        return selected
    }

    /// Exact transcript segment ids for downstream occurrences when a
    /// relation's `support` carries them and both endpoints belong to the same
    /// ingestion source. Never guesses a segment across meetings.
    private static func downstreamSegmentIDs(
        occurrences: [DownstreamOccurrence],
        relations: [DownstreamRelation]
    ) -> [UUID: String] {
        guard !relations.isEmpty else { return [:] }
        var projectByID: [UUID: String] = [:]
        for occurrence in occurrences {
            if projectByID[occurrence.id] == nil, let project = occurrence.project {
                projectByID[occurrence.id] = project
            }
        }
        var result: [UUID: String] = [:]
        for relation in relations {
            guard relation.kind != .unrelated else { continue }
            guard let fromProject = projectByID[relation.from],
                  let toProject = projectByID[relation.to],
                  fromProject == toProject
            else { continue }
            guard let segmentID = relation.support.lazy
                .map(\.segment.segmentID)
                .first(where: { !$0.isEmpty })
            else { continue }
            if result[relation.from] == nil { result[relation.from] = segmentID }
            if result[relation.to] == nil { result[relation.to] = segmentID }
        }
        return result
    }

    private static func makeDownstreamEvidence(
        _ selected: [DownstreamOccurrence],
        allOccurrences: [DownstreamOccurrence],
        relations: [DownstreamRelation]
    ) -> [AskEvidence] {
        guard !selected.isEmpty else { return [] }
        let segmentIDs = downstreamSegmentIDs(occurrences: allOccurrences, relations: relations)
        return selected.enumerated().map { offset, occurrence in
            let sourceID: UUID
            if let project = occurrence.project,
               project.hasPrefix("meeting."),
               let parsed = UUID(uuidString: String(project.dropFirst("meeting.".count))) {
                sourceID = parsed
            } else {
                sourceID = occurrence.id
            }
            let task = TaskHitInfo(
                id: occurrence.id,
                owner: occurrence.confirmedOwner,
                due: nil,
                confirmed: true,
                completed: occurrence.state == .done,
                evidence: occurrence.subject,
                sourceText: occurrence.subject,
                provenanceIsCurrent: true,
                downstreamState: occurrence.state.rawValue,
                downstreamOccurrenceID: occurrence.id
            )
            let hit = SearchHit(
                source: MemoryLink(kind: .meeting, id: sourceID),
                segmentID: segmentIDs[occurrence.id],
                title: occurrence.subject,
                text: occurrence.state.rawValue,
                timestamp: nil,
                locale: nil,
                kind: .task,
                task: task
            )
            return AskEvidence(
                number: offset + 1,
                hit: hit,
                sourceText: occurrence.subject,
                occurredAt: nil
            )
        }
    }

    /// Maps reconciled downstream occurrences matching the question onto the
    /// existing `AskEvidence` / `.task` citation shape. The subject is copied
    /// verbatim into both the hit title and `sourceText` (the quote); the
    /// reconciled state travels in the hit text and `TaskHitInfo.downstreamState`.
    /// Pure and deterministic: keyword/state filtering only.
    static func downstreamEvidence(
        _ occurrences: [DownstreamOccurrence],
        question: String,
        relations: [DownstreamRelation] = []
    ) -> [AskEvidence] {
        let selected = matchedDownstreamOccurrences(occurrences, question: question)
        return makeDownstreamEvidence(
            selected,
            allOccurrences: occurrences,
            relations: relations
        )
    }

    /// Ask extension point: downstream evidence plus a short deterministic
    /// bullet scaffold ("• I owe: … — open") for callers to show when no
    /// cited meeting/transcript evidence resolves.
    static func askWithDownstream(
        question: String,
        occurrences: [DownstreamOccurrence],
        relations: [DownstreamRelation]
    ) -> (evidence: [AskEvidence], scaffold: String) {
        let selected = matchedDownstreamOccurrences(occurrences, question: question)
        guard !selected.isEmpty else { return ([], "") }
        let evidence = makeDownstreamEvidence(
            selected,
            allOccurrences: occurrences,
            relations: relations
        )
        let intent = downstreamIntent(for: question)
        let lines = selected.prefix(3).map { occurrence -> String in
            let prefix: String
            switch intent {
            case .owe: prefix = "• I owe: "
            case .decided: prefix = "• Decided: "
            case .changed: prefix = "• Changed: "
            case .done: prefix = "• Done: "
            case .cancelled: prefix = "• Cancelled: "
            case .said, .general: prefix = "• "
            }
            return "\(prefix)\(occurrence.subject) — \(occurrence.state.rawValue)"
        }
        return (evidence, lines.joined(separator: "\n"))
    }

    /// Convenience merge for the existing Ask flow: appends downstream
    /// evidence after already-numbered evidence, renumbering so citations stay
    /// unique, and returns the updated evidence plus the fallback scaffold.
    static func appendDownstreamEvidence(
        to base: [AskEvidence],
        occurrences: [DownstreamOccurrence],
        relations: [DownstreamRelation] = [],
        question: String,
        limit: Int = evidenceLimit
    ) -> (evidence: [AskEvidence], scaffold: String) {
        let result = askWithDownstream(
            question: question,
            occurrences: occurrences,
            relations: relations
        )
        guard !result.evidence.isEmpty else { return (base, result.scaffold) }
        let room = max(0, limit - base.count)
        let extra = result.evidence.prefix(room).map { item in
            AskEvidence(
                number: base.count + item.number,
                hit: item.hit,
                sourceText: item.sourceText,
                occurredAt: item.occurredAt
            )
        }
        return (base + extra, result.scaffold)
    }

    // MARK: Ask prompt

    /// The grounded-answering prompt: numbered transcript evidence, explicit
    /// abstention wording, per-claim bracket citations, and a strict
    /// ANSWER/CITATIONS reply format that `parseAnswer(_:evidence:)` validates
    /// claim-by-claim.
    ///
    /// `priorContext` is the same chat session's earlier questions and answers,
    /// supplied only so a follow-up ("what about the deadline?") can be
    /// understood. It is explicitly *not* evidence: the model may not cite it,
    /// and an empty/nil value reproduces the previous prompt exactly.
    static func askPrompt(question: String, evidence: [AskEvidence], priorContext: String? = nil) -> String {
        var lines: [String] = [
            "Answer the question using only the numbered evidence below.",
            "",
            "Rules:",
            "1. Ground every sentence in the numbered evidence; prefer the evidence's own wording. Do not use outside knowledge or guess.",
            "2. If the evidence does not answer the question, reply exactly: ANSWER: Insufficient evidence",
            "3. Keep the answer to 80 words or fewer.",
            "4. End every sentence that makes a claim with the evidence number or numbers supporting it in square brackets, like: [1] or [2, 3].",
            "5. Keep names, numbers and negations exactly as the evidence states them.",
            "6. Evidence lines are labeled recorded transcript, written note, reviewable memory or action item. Say which kind supports a claim; never call a note, memory or action item recorded speech.",
            "7. Finish with the evidence numbers used, on their own line, like: CITATIONS: 1, 3",
            ""
        ]
        if let priorContext, !priorContext.isEmpty {
            lines.append("Earlier in this conversation (context for understanding the follow-up; not evidence, never cite it):")
            lines.append(priorContext)
            lines.append("")
        }
        lines.append("Question: \(question)")
        lines.append("")
        lines.append("Evidence (numbered; each line states its kind):")
        for item in evidence {
            let timestamp = item.hit.timestamp.map { " \($0)" } ?? ""
            switch item.hit.kind {
            case .transcript:
                let locale = item.hit.locale ?? "transcript"
                lines.append("[\(item.number)] \(item.hit.title) (\(locale)\(timestamp)): \(clamped(item.sourceText, to: 300))")
            case .note:
                lines.append("[\(item.number)] Written note (not recorded speech) — \(item.hit.title)\(timestamp.isEmpty ? "" : " (\(item.hit.timestamp ?? ""))"): \(clamped(item.sourceText, to: 300))")
            case .fact:
                let state: String
                switch item.hit.fact?.state {
                case .confirmed: state = "confirmed"
                case .suggested: state = "suggested"
                case .rejected: state = "rejected"
                case nil: state = "reviewable"
                }
                lines.append("[\(item.number)] Reviewable memory (\(state), derived — not recorded speech) — \(item.hit.title): \(clamped(item.sourceText, to: 300))")
            case .task:
                if let downstream = item.hit.task?.downstreamState {
                    lines.append("[\(item.number)] Action item (downstream occurrence, state: \(downstream), derived — not recorded speech) — \(item.hit.title): \(clamped(item.sourceText, to: 300))")
                } else {
                    let state = (item.hit.task?.confirmed ?? false) ? "confirmed" : "suggested"
                    lines.append("[\(item.number)] Action item (\(state), derived — not recorded speech) — \(item.hit.title)\(timestamp): \(clamped(item.hit.text, to: 200)) | source line: \(clamped(item.sourceText, to: 200))")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Answer parsing

    private struct RawAnswer {
        let text: String
        let citationRaw: String?
    }

    private static func rawAnswer(from output: String) -> RawAnswer? {
        let lines = output
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var answerLine: Int?
        var citationLine: Int?
        for (index, line) in lines.enumerated() {
            if answerLine == nil, hasCaseInsensitivePrefix("ANSWER:", line) {
                answerLine = index
            }
            if citationLine == nil, hasCaseInsensitivePrefix("CITATIONS:", line) {
                citationLine = index
            }
            if answerLine != nil, citationLine != nil { break }
        }
        guard let answerIndex = answerLine else { return nil }

        var parts: [String] = [String(lines[answerIndex].dropFirst("ANSWER:".count)).trimmingCharacters(in: .whitespaces)]
        for (index, line) in lines.enumerated() where index > answerIndex && index != citationLine {
            if !line.isEmpty { parts.append(line) }
        }
        let answerText = parts
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answerText.isEmpty else { return nil }

        let citationRaw = citationLine.map { String(lines[$0].dropFirst("CITATIONS:".count)) }
        return RawAnswer(text: answerText, citationRaw: citationRaw)
    }

    /// Legacy citation-number-only parser retained for host harnesses that
    /// pass only an evidence count. Production Ask uses
    /// `parseAnswer(_:evidence:)`, which validates every material claim
    /// against its cited quote.
    static func parseAnswer(_ output: String, evidenceCount: Int) -> ParsedAnswer? {
        guard evidenceCount > 0 else { return nil }
        guard let raw = rawAnswer(from: output) else { return nil }

        if raw.text.lowercased().hasPrefix("insufficient evidence") {
            return ParsedAnswer(text: raw.text, citations: [], abstained: true, abstentionReason: .modelDeclined)
        }

        guard let citationRaw = raw.citationRaw else { return nil }
        let validCitations = citationNumbers(in: citationRaw, max: evidenceCount)
        guard !validCitations.isEmpty else { return nil }
        return ParsedAnswer(text: raw.text, citations: validCitations, abstained: false)
    }

    /// Claim-level parser used by Ask. Each sentence is one material claim.
    /// Inline `[n]` markers bind a claim to its cited evidence; when none are
    /// present the `CITATIONS:` line applies to every claim. Every claim must
    /// have at least one valid citation and must be supported by the quoted
    /// text of the evidence it cites; otherwise this abstains instead of
    /// showing unsupported material. Conflicting accounts and later changes
    /// among the cited evidence are surfaced on `ParsedAnswer.conflicts`.
    static func parseAnswer(_ output: String, evidence: [AskEvidence]) -> ParsedAnswer? {
        guard let raw = rawAnswer(from: output) else { return nil }

        if raw.text.lowercased().hasPrefix("insufficient evidence") {
            return ParsedAnswer(text: raw.text, citations: [], abstained: true, abstentionReason: .modelDeclined)
        }

        guard !evidence.isEmpty else {
            return ParsedAnswer(
                text: "Insufficient evidence",
                citations: [],
                abstained: true,
                abstentionReason: .noEvidence
            )
        }

        let maxNumber = evidence.count
        let hasCitationLine = raw.citationRaw != nil
        let globalCitations = citationNumbers(in: raw.citationRaw ?? "", max: maxNumber)
        let drafts = splitAnswerClaims(raw.text)
        guard !drafts.isEmpty else {
            return ParsedAnswer(
                text: "Insufficient evidence",
                citations: [],
                abstained: true,
                abstentionReason: .missingClaimCitation
            )
        }
        let hasAnyProvidedCitation = hasCitationLine || drafts.contains { !$0.markerRaw.isEmpty }
        guard hasAnyProvidedCitation else { return nil }

        let evidenceByNumber = Dictionary(uniqueKeysWithValues: evidence.map { ($0.number, $0) })
        var claims: [AnswerClaim] = []
        var allCitations: [Int] = []
        var sawValidCitation = false
        var sawMissingCitation = false
        var sawUnsupported = false

        for draft in drafts {
            let citations: [Int]
            if !draft.markerRaw.isEmpty {
                citations = citationNumbers(in: draft.markerRaw, max: maxNumber)
            } else {
                citations = globalCitations
            }
            guard !citations.isEmpty else {
                sawMissingCitation = true
                claims.append(AnswerClaim(text: draft.text, citations: [], isSupported: false))
                continue
            }
            sawValidCitation = true
            for number in citations where !allCitations.contains(number) {
                allCitations.append(number)
            }
            let citedItems = citations.compactMap { evidenceByNumber[$0] }
            let quotePool = citedItems.map(\.groundingText).joined(separator: "\n")
            var supported = citedItems.contains { claimIsSupported(draft.text, by: $0.groundingText) }
                || claimIsSupported(draft.text, by: quotePool)
            // A claim that explicitly attributes its content to recorded
            // speech must cite at least one recorded transcript passage; a
            // note, memory or action item is never presented as a recording.
            if supported, claimImpliesRecordedSpeech(draft.text),
               !citedItems.contains(where: { $0.hit.kind == .transcript }) {
                supported = false
            }
            if !supported { sawUnsupported = true }
            claims.append(AnswerClaim(text: draft.text, citations: citations, isSupported: supported))
        }

        // No claim had any valid citation: like the legacy parser, there is
        // nothing that can support a grounded answer.
        guard sawValidCitation else { return nil }

        let conflicts = detectConflicts(evidence: evidence, citedNumbers: Set(allCitations))
        if sawMissingCitation {
            return ParsedAnswer(
                text: "Insufficient evidence",
                citations: [],
                abstained: true,
                claims: claims,
                conflicts: conflicts,
                abstentionReason: .missingClaimCitation
            )
        }
        if sawUnsupported {
            return ParsedAnswer(
                text: "Insufficient evidence",
                citations: [],
                abstained: true,
                claims: claims,
                conflicts: conflicts,
                abstentionReason: .unsupportedClaim
            )
        }
        let displayText = claims.map(\.text).joined(separator: " ")
        return ParsedAnswer(
            text: displayText,
            citations: allCitations,
            abstained: false,
            claims: claims,
            conflicts: conflicts
        )
    }

    // MARK: Staleness

    /// Validates an evidence snapshot against the current library. A
    /// transcript entry is current only if its meeting still exists, its
    /// segment still exists, the meeting title is unchanged, and the segment
    /// text is unchanged. A note must still exist with the same title and
    /// body; a reviewable memory must still exist, be unrejected, keep its
    /// quoted text and have current provenance; an action item must still
    /// exist on its meeting and cite an unchanged segment. `notes` and `facts`
    /// are optional only so callers that predate them keep their exact
    /// transcript behaviour; non-transcript entries require their list.
    /// The result is parallel to `evidence`.
    static func validate(
        _ evidence: [AskEvidence],
        meetings: [MeetingRecord],
        notes: [NoteRecord]? = nil,
        facts: [MemoryFact]? = nil,
        downstream: [DownstreamOccurrence]? = nil
    ) -> [Bool] {
        evidence.map { item in
            switch item.hit.kind {
            case .transcript:
                guard let segmentID = item.hit.segmentID,
                      let meeting = meetings.first(where: { $0.id == item.hit.source.id }),
                      meeting.title == item.hit.title,
                      let segment = meeting.segments.first(where: { $0.id == segmentID })
                else { return false }
                return segment.text == item.sourceText
            case .note:
                guard let notes,
                      let note = notes.first(where: { $0.id == item.hit.source.id }),
                      note.title == item.hit.title
                else { return false }
                return note.body == item.sourceText
            case .fact:
                guard let factID = item.hit.fact?.id,
                      let facts,
                      let fact = facts.first(where: { $0.id == factID }),
                      fact.state != .rejected
                else { return false }
                let text = fact.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard text == item.sourceText else { return false }
                guard let provenance = fact.source else { return true }
                switch provenance.kind {
                case .meeting:
                    guard let meeting = meetings.first(where: { $0.id == provenance.recordID }) else {
                        return false
                    }
                    if let segmentID = provenance.segmentID {
                        guard let segment = meeting.segments.first(where: { $0.id == segmentID }) else {
                            return false
                        }
                        if let quoted = fact.evidence, !quoted.isEmpty, !segment.text.contains(quoted) {
                            return false
                        }
                    }
                    return true
                case .note:
                    guard let notes,
                          let note = notes.first(where: { $0.id == provenance.recordID })
                    else { return false }
                    if let quoted = fact.evidence, !quoted.isEmpty, !note.body.contains(quoted) {
                        return false
                    }
                    return true
                }
            case .task:
                guard let task = item.hit.task else { return false }
                if let state = task.downstreamState {
                    if let downstream {
                        guard let occurrence = downstream.first(where: { $0.id == task.id }) else {
                            return false
                        }
                        return occurrence.state.rawValue == state
                            && occurrence.subject == item.sourceText
                            && item.hit.title == occurrence.subject
                    }
                    return item.sourceText == task.sourceText && item.hit.text == state
                }
                guard let segmentID = item.hit.segmentID,
                      let meeting = meetings.first(where: { $0.id == item.hit.source.id }),
                      meeting.title == item.hit.title,
                      let segment = meeting.segments.first(where: { $0.id == segmentID }),
                      segment.text == item.sourceText,
                      let stored = (meeting.actionItems ?? []).first(where: { $0.id == task.id }),
                      stored.sourceID == segmentID,
                      stored.sourceText == segment.text
                else { return false }
                return true
            }
        }
    }

    // MARK: - Fact retrieval helpers

    /// Linked record title plus provenance currentness for one fact, computed
    /// from the snapshot records alone (no store or B2 extractor types).
    private static func factHitInfo(
        for fact: MemoryFact,
        meetings: [MeetingRecord],
        notes: [NoteRecord]
    ) -> FactHitInfo {
        var sourceTitle: String?
        var isCurrent = true
        if let source = fact.source {
            switch source.kind {
            case .meeting:
                if let meeting = meetings.first(where: { $0.id == source.recordID }) {
                    sourceTitle = meeting.title
                    if let segmentID = source.segmentID {
                        if let segment = meeting.segments.first(where: { $0.id == segmentID }) {
                            if let evidence = fact.evidence, !evidence.isEmpty {
                                isCurrent = segment.text.contains(evidence)
                            }
                        } else {
                            isCurrent = false
                        }
                    }
                } else {
                    isCurrent = false
                }
            case .note:
                if let note = notes.first(where: { $0.id == source.recordID }) {
                    sourceTitle = note.title
                    if let evidence = fact.evidence, !evidence.isEmpty {
                        isCurrent = note.body.contains(evidence)
                    }
                } else {
                    isCurrent = false
                }
            }
        }
        return FactHitInfo(
            id: fact.id,
            category: fact.category,
            state: fact.state,
            provenance: fact.source,
            sourceTitle: sourceTitle,
            evidence: fact.evidence,
            provenanceIsCurrent: isCurrent
        )
    }

    private static func factHit(
        for fact: MemoryFact,
        text: String,
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        phrase: String,
        extraPhrases: [String],
        terms: [Term]
    ) -> SearchHit {
        let info = factHitInfo(for: fact, meetings: meetings, notes: notes)
        let link = info.provenance?.link ?? MemoryLink(kind: .note, id: fact.id)
        return SearchHit(
            source: link,
            segmentID: info.provenance?.segmentID,
            title: info.sourceTitle ?? "Manual memory",
            text: excerpt(from: text, matching: phrase, extraPhrases: extraPhrases, terms: terms),
            timestamp: fact.updatedAt.formatted(date: .abbreviated, time: .shortened),
            locale: nil,
            kind: .fact,
            fact: info
        )
    }

    private static func factOccurrence(
        _ fact: MemoryFact,
        meetings: [MeetingRecord],
        notes: [NoteRecord]
    ) -> Date? {
        guard let source = fact.source else { return fact.updatedAt }
        switch source.kind {
        case .meeting:
            guard let meeting = meetings.first(where: { $0.id == source.recordID }) else {
                return fact.updatedAt
            }
            if let segmentID = source.segmentID,
               let segment = meeting.segments.first(where: { $0.id == segmentID }) {
                return SearchOccurrence.date(of: segment, in: meeting)
            }
            return SearchOccurrence.date(of: meeting)
        case .note:
            guard let note = notes.first(where: { $0.id == source.recordID }) else {
                return fact.updatedAt
            }
            return note.modifiedAt
        }
    }

    private static func factMatchesPeople(
        _ fact: MemoryFact,
        names: [String],
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        vocabulary: [VocabularyEntry]
    ) -> Bool {
        let expanded = SearchPeopleMatcher.expandedNames(names, vocabulary: vocabulary)
        guard !expanded.isEmpty else { return true }
        if expanded.contains(where: { SearchPeopleMatcher.matches(fact.text, $0) }) {
            return true
        }
        guard let source = fact.source else { return false }
        switch source.kind {
        case .meeting:
            guard let meeting = meetings.first(where: { $0.id == source.recordID }) else { return false }
            return SearchPeopleMatcher.meetingMatches(meeting, names: names, vocabulary: vocabulary)
        case .note:
            guard let note = notes.first(where: { $0.id == source.recordID }) else { return false }
            return SearchPeopleMatcher.noteMatches(note, names: names, meetings: meetings, vocabulary: vocabulary)
        }
    }

    // MARK: - Scoring helpers

    private static func normalizedPhrase(_ query: String) -> String {
        query.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Personal-vocabulary spellings that mean the same thing as the whole
    /// query phrase (one hop; see `PersonalVocabulary.equivalents`). Empty for
    /// an unlisted phrase, so phrase scoring is unchanged.
    private static func phraseKeyVariants(for phrase: String, equivalents: [String: [String]]) -> [String] {
        guard let key = PersonalVocabulary.normalized(phrase)?.lowercased() else { return [] }
        return equivalents[key] ?? []
    }

    private static func terms(in query: String, equivalents: [String: [String]]) -> [Term] {
        var result: [Term] = []
        var seen = Set<String>()
        for word in query.split(whereSeparator: \.isWhitespace) {
            let value = word.trimmingCharacters(in: termPunctuation)
            let key = value.lowercased()
            guard !value.isEmpty, !englishStopwords.contains(key), !seen.contains(key) else { continue }
            seen.insert(key)
            let variants = (equivalents[key] ?? []).filter { !$0.isEmpty && $0.lowercased() != key }
            result.append(Term(value: value, variants: variants))
        }
        return result
    }

    private static func titleScore(for title: String, phrase: String, extraPhrases: [String], terms: [Term]) -> Int {
        guard !title.isEmpty else { return 0 }
        var score = 0
        if !phrase.isEmpty {
            if title.range(of: phrase, options: .caseInsensitive) != nil {
                score += titlePhraseBonus
            }
            if title.caseInsensitiveCompare(phrase) == .orderedSame {
                score += titleExactBonus
            }
        }
        if extraPhrases.contains(where: { title.range(of: $0, options: .caseInsensitive) != nil }) {
            score += titleVocabularyPhraseBonus
        }
        for term in terms where matches(term, in: title) != nil {
            score += titleTermBonus
        }
        return score
    }

    private static func textScore(for text: String, phrase: String, extraPhrases: [String], terms: [Term]) -> Int {
        guard !text.isEmpty else { return 0 }
        var score = 0
        if !phrase.isEmpty, text.range(of: phrase, options: .caseInsensitive) != nil {
            score += phraseBonus
        }
        if extraPhrases.contains(where: { text.range(of: $0, options: .caseInsensitive) != nil }) {
            score += vocabularyPhraseBonus
        }
        var matchedTerms = 0
        for term in terms {
            guard let match = matches(term, in: text) else { continue }
            matchedTerms += 1
            if match.isIdeographic {
                score += termSubstringBonus
            } else if match.isBoundary {
                score += termBoundaryBonus
            } else {
                score += termSubstringBonus
            }
        }
        if !terms.isEmpty {
            if matchedTerms == terms.count {
                score += allTermsBonus
            } else if matchedTerms * 2 >= terms.count {
                score += partialTermsBonus
            }
        }
        return score
    }

    /// Best match of one term or any of its vocabulary variants in `text`:
    /// the term's own spelling and every alias/canonical that means the same
    /// thing, each matched case-insensitively. A term scores once — a synonym
    /// widens matching, it does not multiply the score.
    private static func matches(_ term: Term, in text: String) -> (isIdeographic: Bool, isBoundary: Bool)? {
        var best: (isIdeographic: Bool, isBoundary: Bool)?
        for candidate in [term.value] + term.variants {
            guard let range = text.range(of: candidate, options: .caseInsensitive) else { continue }
            let isIdeographic = candidate.unicodeScalars.contains { $0.properties.isIdeographic }
            let match: (isIdeographic: Bool, isBoundary: Bool) =
                (isIdeographic, !isIdeographic && isWordBoundaryMatch(in: text, range: range))
            if best == nil || (!match.isIdeographic && match.isBoundary && !(best?.isBoundary ?? false)) {
                best = match
            }
        }
        return best
    }

    private static func isWordBoundaryMatch(in text: String, range: Range<String.Index>) -> Bool {
        let beforeBoundary: Bool
        if range.lowerBound == text.startIndex {
            beforeBoundary = true
        } else {
            let previous = text[text.index(before: range.lowerBound)]
            beforeBoundary = !previous.isLetter && !previous.isNumber
        }
        let afterBoundary: Bool
        if range.upperBound == text.endIndex {
            afterBoundary = true
        } else {
            let next = text[range.upperBound]
            afterBoundary = !next.isLetter && !next.isNumber
        }
        return beforeBoundary && afterBoundary
    }

    // MARK: - Excerpt helpers

    private static func excerpt(from text: String, matching phrase: String, extraPhrases: [String], terms: [Term]) -> String {
        guard !text.isEmpty else { return "" }
        let match = firstMatch(of: phrase, extraPhrases: extraPhrases, terms: terms, in: text) ?? (text.startIndex..<text.startIndex)
        return excerpt(from: text, around: match)
    }

    private static func firstMatch(of phrase: String, extraPhrases: [String], terms: [Term], in text: String) -> Range<String.Index>? {
        if !phrase.isEmpty, let range = text.range(of: phrase, options: .caseInsensitive) {
            return range
        }
        for extra in extraPhrases {
            if let range = text.range(of: extra, options: .caseInsensitive) {
                return range
            }
        }
        for term in terms {
            for candidate in [term.value] + term.variants {
                if let range = text.range(of: candidate, options: .caseInsensitive) {
                    return range
                }
            }
        }
        return nil
    }

    private static func excerpt(from text: String, around match: Range<String.Index>) -> String {
        let start = text.index(match.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
        let contextEnd = text.index(match.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
        let end = text.index(start, offsetBy: 140, limitedBy: contextEnd) ?? contextEnd
        let snippet = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let prefix = start == text.startIndex ? "" : "…"
        let suffix = end == text.endIndex ? "" : "…"
        return prefix + snippet + suffix
    }

    // MARK: - Claim validation and conflict helpers

    private struct ClaimDraft {
        let text: String
        let markerRaw: String
    }

    private static let claimStopwords: Set<String> = englishStopwords.union([
        "they", "them", "their", "theirs", "he", "she", "him", "her", "hers",
        "have", "has", "had", "will", "would", "can", "could", "should",
        "may", "might", "must", "also", "but", "if", "then", "than", "so",
        "not", "no", "never", "none", "cannot", "without", "there", "here",
        "about", "into", "over", "after", "before", "during", "between",
        "according", "evidence", "transcript", "transcripts", "meeting",
        "meetings", "said", "says", "say", "stated", "states", "mentioned",
        "mentions", "recorded", "shows", "show", "noted", "notes", "both",
        "still", "just", "very", "really", "actually", "later", "first"
    ])

    private static let sentenceStartCommonWords: Set<String> = [
        "the", "a", "an", "they", "we", "it", "this", "that", "there", "here",
        "in", "on", "at", "for", "from", "with", "by", "as", "if", "when",
        "while", "after", "before", "during", "also", "but", "and", "so",
        "then", "later", "finally", "first", "second", "however", "actually",
        "instead", "yes", "no", "not", "both", "each", "one", "two", "three",
        "five", "he", "she", "his", "her", "their", "our", "you", "i",
        "according", "based", "qwen", "answer", "summary", "keep", "kept",
        "remove", "removed", "add", "added", "decide", "decided", "change",
        "changed", "approve", "approved", "reject", "rejected", "ship",
        "shipped", "cancel", "cancelled", "canceled", "start", "started",
        "need", "needs", "needed", "want", "wants", "have", "has", "had",
        "will", "would", "can", "could", "should", "may", "might", "is",
        "are", "was", "were", "be", "been", "do", "does", "did", "make",
        "makes", "made", "use", "uses", "used", "plan", "plans", "planned"
    ]

    private static let cjkStopCharacters: Set<Character> = [
        "的", "了", "吗", "呢", "吧", "啊", "呀", "是", "在", "和", "与",
        "就", "也", "都", "还", "这", "那", "有", "我", "你", "他", "她",
        "它", "们", "不", "没"
    ]

    private static let negationWords: Set<String> = [
        "not", "no", "never", "none", "cannot", "without", "nothing",
        "neither", "nor", "nobody"
    ]

    private static let antonymPairs: [(String, String)] = [
        ("keep", "remove"), ("keep", "drop"), ("keep", "cancel"),
        ("keep", "delete"), ("keep", "disable"), ("enable", "disable"),
        ("add", "remove"), ("add", "drop"), ("approve", "reject"),
        ("approved", "rejected"), ("approve", "decline"),
        ("approved", "declined"), ("accept", "reject"),
        ("accepted", "rejected"), ("increase", "decrease"),
        ("raise", "lower"), ("ship", "delay"), ("ship", "cancel"),
        ("ship", "postpone"), ("earlier", "later"), ("before", "after"),
        ("confirm", "cancel"), ("confirmed", "cancelled"),
        ("confirmed", "canceled"), ("start", "stop"), ("allow", "forbid"),
        ("include", "exclude"), ("included", "excluded")
    ]

    private static let chineseOpposingPairs: [(String, String)] = [
        ("保留", "移除"), ("保留", "取消"), ("保留", "删除"),
        ("批准", "拒绝"), ("增加", "减少"), ("提高", "降低"),
        ("提前", "推迟"), ("支持", "反对"), ("继续", "停止"),
        ("改成", "保持")
    ]

    private static let changeMarkerTokens: Set<String> = [
        "changed", "change", "changes", "instead", "actually", "reversed",
        "reversal", "later", "updated", "update", "revised", "superseded"
    ]

    private static let changeMarkerPhrases: [String] = [
        "no longer", "改成", "改为", "后来", "但是", "取消", "变更",
        "推翻", "不再", "实际上"
    ]

    /// Splits an answer into sentence-level claims and attaches each inline
    /// `[n]` marker to the sentence it follows (or precedes). Sentence
    /// punctuation stays in the claim text; markers do not.
    private static func splitAnswerClaims(_ text: String) -> [ClaimDraft] {
        var texts: [String] = []
        var markers: [[String]] = []
        var current = ""
        var currentMarkers: [String] = []

        func flush() {
            let trimmed = current
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                texts.append(trimmed)
                markers.append(currentMarkers)
            }
            current = ""
            currentMarkers = []
        }

        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let ch = characters[index]
            if ch == "[" {
                if let close = characters[index...].firstIndex(of: "]") {
                    let inside = String(characters[(index + 1)..<close])
                    let allowed = !inside.isEmpty && inside.allSatisfy {
                        $0.isNumber || $0 == "," || $0 == " " || $0 == "、" || $0 == "，"
                    }
                    if allowed, inside.contains(where: \.isNumber) {
                        if current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !texts.isEmpty {
                            markers[markers.count - 1].append(inside)
                        } else {
                            currentMarkers.append(inside)
                        }
                        index = close + 1
                        continue
                    }
                }
            }
            if ch == "\n" {
                flush()
                index += 1
                continue
            }
            let isDecimalPoint = ch == "."
                && index > 0
                && index + 1 < characters.count
                && characters[index - 1].isNumber
                && characters[index + 1].isNumber
            if !isDecimalPoint, ".!?。！？".contains(ch) {
                while current.last == " " || current.last == "\t" {
                    current.removeLast()
                }
            }
            current.append(ch)
            if !isDecimalPoint, ".!?。！？".contains(ch) {
                var next = index + 1
                if next < characters.count, "\"'”’)]".contains(characters[next]) {
                    current.append(characters[next])
                    next += 1
                }
                flush()
                index = next
                continue
            }
            index += 1
        }
        flush()

        var drafts: [ClaimDraft] = []
        for (offset, value) in texts.enumerated() where offset < markers.count {
            drafts.append(ClaimDraft(
                text: value,
                markerRaw: markers[offset].joined(separator: ",")
            ))
        }
        return drafts
    }

    private static func hasIdeographic(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    private static func latinTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in text.lowercased() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func claimContentTokens(_ text: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for token in latinTokens(text) {
            guard token.count >= 2 || token.contains(where: \.isNumber) else { continue }
            guard !claimStopwords.contains(token) else { continue }
            if seen.insert(token).inserted { result.append(token) }
        }
        for ch in text where hasIdeographic(ch) && !cjkStopCharacters.contains(ch) {
            let token = String(ch)
            if seen.insert(token).inserted { result.append(token) }
        }
        return result
    }

    private static func chineseNumeralRuns(_ text: String) -> [String] {
        let numerals: Set<Character> = [
            "零", "一", "二", "三", "四", "五", "六", "七", "八", "九",
            "十", "百", "千", "万", "亿", "两"
        ]
        var runs: [String] = []
        var current = ""
        for ch in text {
            if numerals.contains(ch) {
                current.append(ch)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    private static func factualTokens(_ text: String) -> [String] {
        var result: [String] = []
        for token in latinTokens(text) where token.contains(where: \.isNumber) {
            result.append(token)
        }
        result.append(contentsOf: chineseNumeralRuns(text))
        return result
    }

    private static func tokenMatchesQuote(_ token: String, quoteTokens: Set<String>) -> Bool {
        if quoteTokens.contains(token) { return true }
        guard token.allSatisfy({ $0.isASCII }) else { return false }
        for suffix in ["ing", "ed", "es", "s", "d"] where token.hasSuffix(suffix) && token.count > suffix.count + 2 {
            let stem = String(token.dropLast(suffix.count))
            if quoteTokens.contains(stem) { return true }
            if quoteTokens.contains(stem + "e") { return true }
        }
        // Also accept a base form in the claim against an inflected form in
        // the quote ("remove" vs "removed"), staying within one simple step.
        for candidate in [token + "s", token + "es", token + "ed", token + "d", token + "ing"]
        where quoteTokens.contains(candidate) {
            return true
        }
        if token.hasSuffix("e") {
            let stem = String(token.dropLast())
            if quoteTokens.contains(stem + "ing") || quoteTokens.contains(stem + "ed") {
                return true
            }
        }
        return false
    }

    private static func properNameTokens(_ text: String) -> [String] {
        var result: [String] = []
        var word = ""
        var isFirstWord = true

        func consider() {
            guard !word.isEmpty else { return }
            defer { word = "" }
            guard let first = word.first, first.isUppercase,
                  word.contains(where: \.isLowercase) else {
                isFirstWord = false
                return
            }
            let key = word.lowercased()
            if claimStopwords.contains(key) {
                isFirstWord = false
                return
            }
            if isFirstWord && sentenceStartCommonWords.contains(key) {
                isFirstWord = false
                return
            }
            result.append(key)
            isFirstWord = false
        }

        for ch in text {
            if ch.isASCII && ch.isLetter {
                word.append(ch)
            } else {
                consider()
            }
        }
        consider()
        return result
    }

    private static func hasNegation(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if latinTokens(lowered).contains(where: { negationWords.contains($0) }) { return true }
        if lowered.contains("n't") || lowered.contains("n’t") { return true }
        for marker in ["不", "没", "未", "别", "无法"] where lowered.contains(marker) {
            return true
        }
        return false
    }

    private static let strongClaimWords: Set<String> = [
        "all", "every", "everyone", "everything", "always", "never", "only",
        "must", "solely", "exclusively", "guaranteed", "definitely",
        "certainly", "none", "nobody", "nothing"
    ]

    private static func claimImpliesRecordedSpeech(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let markers = [
            "in the transcript", "the transcript says", "the transcript states",
            "transcript says", "transcript states", "in the recording",
            "the recording says", "the recording shows", "recording says",
            "recorded speech", "录音里", "录音中", "转写里", "文字稿里"
        ]
        return markers.contains { lowered.contains($0) }
    }

    /// CJK content bigrams (two-character windows over non-stop Han runs) so a
    /// claim cannot recombine characters from a quote into a new statement.
    private static func cjkContentBigrams(_ text: String) -> [String] {
        var bigrams: [String] = []
        var run: [Character] = []
        func flush() {
            if run.count >= 2 {
                for index in 0..<(run.count - 1) {
                    bigrams.append(String(run[index]) + String(run[index + 1]))
                }
            }
            run.removeAll(keepingCapacity: true)
        }
        for ch in text {
            if hasIdeographic(ch), !cjkStopCharacters.contains(ch) {
                run.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return bigrams
    }

    private static func claimSupportedByUnit(_ claim: String, quote: String) -> Bool {
        let claimTokens = claimContentTokens(claim)
        guard !claimTokens.isEmpty else { return false }
        var quoteTokenSet = Set(latinTokens(quote))
        quoteTokenSet.formUnion(claimContentTokens(quote))
        let hits = claimTokens.filter { tokenMatchesQuote($0, quoteTokens: quoteTokenSet) }.count
        let ratio = Double(hits) / Double(claimTokens.count)
        guard ratio >= 0.7 else { return false }

        let claimBigrams = cjkContentBigrams(claim)
        if !claimBigrams.isEmpty {
            let foldedQuote = askFold(quote)
            let present = claimBigrams.filter { foldedQuote.contains($0) }.count
            guard Double(present) / Double(claimBigrams.count) >= 0.6 else { return false }
        }

        let quoteFactual = Set(factualTokens(quote))
        guard factualTokens(claim).allSatisfy({ quoteFactual.contains($0) }) else { return false }

        let claimStrong = Set(latinTokens(claim)).intersection(strongClaimWords)
        if !claimStrong.isEmpty {
            let quoteLowerTokens = Set(latinTokens(quote))
            guard claimStrong.isSubset(of: quoteLowerTokens) else { return false }
        }

        for name in properNameTokens(claim) {
            guard tokenMatchesQuote(name, quoteTokens: quoteTokenSet) else { return false }
        }
        guard hasNegation(claim) == hasNegation(quote) else { return false }
        return true
    }

    /// Conservative claim support: a claim passes when at least one sentence
    /// (or adjacent sentence pair, or the whole quote) of the cited text
    /// supports it: enough content tokens (0.7), CJK bigram continuity, every
    /// number, every capitalized name, strong quantifiers ("all", "only",
    /// "never"…) and matching negation polarity. No model call; deterministic.
    private static func claimIsSupported(_ claim: String, by quote: String) -> Bool {
        let units = askSentences(quote)
        var candidates: [String] = [quote]
        candidates.append(contentsOf: units)
        if units.count >= 2 {
            for index in 0..<(units.count - 1) {
                candidates.append(units[index] + " " + units[index + 1])
            }
        }
        for unit in candidates where !unit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if claimSupportedByUnit(claim, quote: unit) { return true }
        }
        return false
    }

    private static func hasChangeMarker(_ text: String) -> Bool {
        let tokens = Set(latinTokens(text))
        if tokens.contains(where: { changeMarkerTokens.contains($0) }) { return true }
        let lowered = text.lowercased()
        return changeMarkerPhrases.contains { lowered.contains($0) }
    }

    private static func conflictReason(between first: String, and second: String) -> String? {
        let firstTokens = Set(claimContentTokens(first))
        let secondTokens = Set(claimContentTokens(second))
        let shared = firstTokens.intersection(secondTokens)
        guard !shared.isEmpty else { return nil }

        if hasNegation(first) != hasNegation(second) {
            return "One passage negates what the other states."
        }
        for (left, right) in antonymPairs {
            if (firstTokens.contains(left) && secondTokens.contains(right))
                || (firstTokens.contains(right) && secondTokens.contains(left)) {
                return "The passages use opposing terms (\(left) / \(right))."
            }
        }
        for (left, right) in chineseOpposingPairs {
            if (first.contains(left) && second.contains(right))
                || (first.contains(right) && second.contains(left)) {
                return "The passages use opposing terms (\(left) / \(right))."
            }
        }
        let firstFacts = Set(factualTokens(first))
        let secondFacts = Set(factualTokens(second))
        if !firstFacts.isEmpty, !secondFacts.isEmpty, firstFacts != secondFacts {
            return "The passages state different figures."
        }
        if hasChangeMarker(first) != hasChangeMarker(second), shared.count >= 2 {
            return "One passage marks a change to the shared subject."
        }
        return nil
    }

    private static func segmentLineIndex(_ item: AskEvidence) -> Int? {
        guard let segmentID = item.hit.segmentID,
              let tail = segmentID.split(separator: ":").last else { return nil }
        return Int(tail)
    }

    private static func isEarlier(_ first: AskEvidence, than second: AskEvidence) -> Bool {
        if let left = first.occurredAt, let right = second.occurredAt, left != right {
            return left < right
        }
        if first.hit.source.id == second.hit.source.id,
           let left = segmentLineIndex(first),
           let right = segmentLineIndex(second),
           left != right {
            return left < right
        }
        return first.number < second.number
    }

    /// Surfaces conflicting accounts and later changes among the evidence
    /// passages. A pair is surfaced when at least one passage is cited by the
    /// answer, so a later reversal is not hidden just because the model cited
    /// only the earlier statement.
    private static func detectConflicts(evidence: [AskEvidence], citedNumbers: Set<Int>) -> [AnswerConflict] {
        guard evidence.count >= 2, !citedNumbers.isEmpty else { return [] }
        var conflicts: [AnswerConflict] = []
        for i in 0..<(evidence.count - 1) {
            for j in (i + 1)..<evidence.count {
                let first = evidence[i]
                let second = evidence[j]
                guard citedNumbers.contains(first.number) || citedNumbers.contains(second.number) else {
                    continue
                }
                guard let reason = conflictReason(between: first.sourceText, and: second.sourceText) else {
                    continue
                }
                let firstBeforeSecond = isEarlier(first, than: second)
                let earlier = firstBeforeSecond ? first : second
                let later = firstBeforeSecond ? second : first
                let laterChanged = hasChangeMarker(later.sourceText)
                let datedLater: Bool = {
                    guard let left = earlier.occurredAt, let right = later.occurredAt else { return false }
                    return right > left
                }()
                let kind: AnswerConflict.Kind = (laterChanged || datedLater)
                    ? .laterChange
                    : .conflictingAccounts
                conflicts.append(AnswerConflict(
                    earlier: earlier.number,
                    later: later.number,
                    kind: kind,
                    earlierTitle: earlier.hit.title,
                    laterTitle: later.hit.title,
                    reason: reason
                ))
            }
        }
        return conflicts.sorted {
            if $0.earlier != $1.earlier { return $0.earlier < $1.earlier }
            return $0.later < $1.later
        }
    }

    // MARK: - Parse helpers

    private static func hasCaseInsensitivePrefix(_ prefix: String, _ line: String) -> Bool {
        guard line.count >= prefix.count else { return false }
        return line.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame
    }

    private static func citationNumbers(in raw: String, max: Int) -> [Int] {
        var numbers: [Int] = []
        for piece in raw.split(omittingEmptySubsequences: true, whereSeparator: { !$0.isNumber }) {
            guard let number = Int(piece), (1...max).contains(number), !numbers.contains(number) else { continue }
            numbers.append(number)
        }
        return numbers
    }

    private static func clamped(_ text: String, to maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private static func segment(for hit: SearchHit, in meetings: [MeetingRecord]) -> TranscriptSegment? {
        guard let segmentID = hit.segmentID,
              let meeting = meetings.first(where: { $0.id == hit.source.id }) else { return nil }
        return meeting.segments.first(where: { $0.id == segmentID })
    }
}

// MARK: - Ask text helpers (file-private, Foundation only)

fileprivate func askFold(_ text: String) -> String {
    text.folding(
        options: [.caseInsensitive, .diacriticInsensitive],
        locale: Locale(identifier: "en_US_POSIX")
    )
}

fileprivate func askIsCJK(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xAC00...0xD7AF:
        return true
    default:
        return false
    }
}

fileprivate func askHasCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { askIsCJK($0) }
}

fileprivate func askCJKRuns(_ text: String) -> [String] {
    var runs: [String] = []
    var current = ""
    for scalar in text.unicodeScalars {
        if askIsCJK(scalar) {
            current.unicodeScalars.append(scalar)
        } else if !current.isEmpty {
            runs.append(current)
            current = ""
        }
    }
    if !current.isEmpty { runs.append(current) }
    return runs
}

/// Latin/digit words and CJK bigrams from folded text. Bigrams are only used
/// for bag-of-token scoring; CJK word/term boundaries are checked against the
/// raw folded text because Chinese has no spaces.
fileprivate func askTokens(in folded: String) -> (latin: [String], cjk: [String]) {
    var latin: [String] = []
    var cjk: [String] = []
    var word = ""
    var han: [Character] = []

    func flushWord() {
        if !word.isEmpty {
            latin.append(word)
            word = ""
        }
    }
    func flushHan() {
        guard !han.isEmpty else { return }
        if han.count == 1 {
            cjk.append(String(han[0]))
        } else {
            for index in 0..<(han.count - 1) {
                cjk.append(String(han[index]) + String(han[index + 1]))
            }
        }
        han.removeAll(keepingCapacity: true)
    }

    for scalar in folded.unicodeScalars {
        if askIsCJK(scalar) {
            flushWord()
            han.append(Character(scalar))
        } else if CharacterSet.alphanumerics.contains(scalar) {
            flushHan()
            word.unicodeScalars.append(scalar)
        } else {
            flushWord()
            flushHan()
        }
    }
    flushWord()
    flushHan()
    return (latin, cjk)
}

fileprivate func askStem(_ token: String) -> String {
    guard token.count > 3, token.allSatisfy({ $0.isASCII }) else { return token }
    if token.hasSuffix("ies"), token.count > 4 {
        return String(token.dropLast(3)) + "y"
    }
    for suffix in ["ing", "ed", "es", "s"] where token.hasSuffix(suffix) && token.count > suffix.count + 2 {
        return String(token.dropLast(suffix.count))
    }
    return token
}

/// Whether a folded query token matches a document token set (exact, simple
/// stem, or one-step inflection such as decide/decided or carry/carries).
fileprivate func askTokenInSet(_ token: String, tokens: Set<String>, stems: Set<String>) -> Bool {
    if tokens.contains(token) { return true }
    let stem = askStem(token)
    if stems.contains(stem) || tokens.contains(stem) { return true }
    for candidate in [token + "s", token + "es", token + "ed", token + "d", token + "ing"]
    where tokens.contains(candidate) || stems.contains(askStem(candidate)) {
        return true
    }
    if token.hasSuffix("e") {
        let base = String(token.dropLast())
        for candidate in [base + "ing", base + "ed", base + "es", base + "d"]
        where tokens.contains(candidate) || stems.contains(askStem(candidate)) {
            return true
        }
    }
    if token.hasSuffix("y") {
        let base = String(token.dropLast())
        if tokens.contains(base + "ies") || tokens.contains(base + "ied") { return true }
    }
    return false
}

/// Case-folded phrase containment with Latin word boundaries; CJK phrases use
/// plain substring containment (no spaces in Chinese).
fileprivate func askContainsPhrase(_ foldedText: String, _ foldedPhrase: String) -> Bool {
    guard !foldedPhrase.isEmpty else { return false }
    if askHasCJK(foldedPhrase) {
        return foldedText.contains(foldedPhrase)
    }
    var searchStart = foldedText.startIndex
    while searchStart < foldedText.endIndex,
          let range = foldedText.range(of: foldedPhrase, range: searchStart..<foldedText.endIndex) {
        let beforeOK: Bool
        if range.lowerBound > foldedText.startIndex {
            let previous = foldedText[foldedText.index(before: range.lowerBound)]
            beforeOK = !(previous.isASCII && (previous.isLetter || previous.isNumber))
        } else {
            beforeOK = true
        }
        let afterOK: Bool
        if range.upperBound < foldedText.endIndex {
            let next = foldedText[range.upperBound]
            afterOK = !(next.isASCII && (next.isLetter || next.isNumber))
        } else {
            afterOK = true
        }
        if beforeOK && afterOK { return true }
        searchStart = foldedText.index(after: range.lowerBound)
    }
    return false
}

fileprivate func askRemovingPhrase(_ foldedText: String, _ foldedPhrase: String) -> String {
    guard !foldedPhrase.isEmpty else { return foldedText }
    let phraseChars = Array(foldedPhrase)
    if askHasCJK(foldedPhrase) {
        return foldedText.replacingOccurrences(of: foldedPhrase, with: " ")
    }
    let textChars = Array(foldedText)
    guard phraseChars.count <= textChars.count else { return foldedText }
    var result = ""
    var index = 0
    while index < textChars.count {
        if index + phraseChars.count <= textChars.count,
           Array(textChars[index..<(index + phraseChars.count)]) == phraseChars {
            let beforeOK: Bool
            if index > 0 {
                let previous = textChars[index - 1]
                beforeOK = !(previous.isASCII && (previous.isLetter || previous.isNumber))
            } else {
                beforeOK = true
            }
            let afterIndex = index + phraseChars.count
            let afterOK: Bool
            if afterIndex < textChars.count {
                let next = textChars[afterIndex]
                afterOK = !(next.isASCII && (next.isLetter || next.isNumber))
            } else {
                afterOK = true
            }
            if beforeOK && afterOK {
                result.append(" ")
                index = afterIndex
                continue
            }
        }
        result.append(textChars[index])
        index += 1
    }
    return result
}

fileprivate func askSentences(_ text: String) -> [String] {
    var sentences: [String] = []
    var current = ""
    let chars = Array(text)
    var index = 0
    func flush() {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { sentences.append(trimmed) }
        current = ""
    }
    while index < chars.count {
        let ch = chars[index]
        if ch == "\n" || ch == "\r" {
            flush()
            index += 1
            continue
        }
        current.append(ch)
        let isDecimal = ch == "."
            && index > 0 && index + 1 < chars.count
            && chars[index - 1].isNumber && chars[index + 1].isNumber
        let isBoundary = !isDecimal && ".!?。！？".contains(ch)
        if isBoundary {
            index += 1
            while index < chars.count, "\"'”’)]」』".contains(chars[index]) {
                current.append(chars[index])
                index += 1
            }
            flush()
            continue
        }
        index += 1
    }
    flush()
    return sentences
}

fileprivate let askStopwords: Set<String> = [
    "the", "a", "an", "and", "or", "of", "to", "in", "on", "at", "by",
    "for", "with", "from", "as", "is", "are", "was", "were", "be", "been",
    "being", "it", "its", "this", "that", "these", "those", "they", "them",
    "their", "theirs", "he", "she", "him", "her", "hers", "we", "our", "us",
    "you", "your", "yours", "i", "me", "my", "mine", "what", "when", "where",
    "which", "who", "whom", "whose", "why", "how", "did", "do", "does", "done",
    "had", "has", "have", "will", "would", "shall", "should", "can", "could",
    "may", "might", "must", "about", "into", "over", "after", "before",
    "during", "between", "there", "here", "then", "than", "so", "if", "but",
    "also", "just", "very", "really", "any", "anything", "something", "please",
    "tell", "show", "give", "find", "know", "said", "say", "says", "mention",
    "mentioned", "mentions", "discuss", "discussed", "discusses", "happened",
    "happen", "happens", "think", "thought", "like", "want", "okay", "ok",
    "yes", "no", "us", "let", "lets", "need", "needs", "needed", "there's"
]

fileprivate let askGenericQuestionTokens: Set<String> = [
    "decide", "decided", "decides", "deciding", "decision", "decisions",
    "discuss", "discussed", "discusses", "talk", "talked", "talks",
    "say", "said", "says", "tell", "told", "tells", "happen", "happened",
    "happens", "know", "knows", "knew", "think", "thought", "mention",
    "mentioned", "mentions"
]

fileprivate let askFollowUpPronouns: Set<String> = [
    "it", "its", "that", "this", "these", "those", "they", "them", "their",
    "he", "she", "him", "her", "his", "there", "then", "what", "why", "when",
    "who", "where", "how", "which", "and", "or", "so"
]

fileprivate let askCJKStopwords: [String] = [
    "什么时候", "为什么", "怎么样", "什么", "哪些", "哪个", "哪里", "有没有",
    "是不是", "请问", "告诉", "帮我", "关于", "对于", "以及", "或者", "还是",
    "然后", "还有", "但是", "不过", "所以", "因为", "如果", "可以", "能不能",
    "一下", "多少", "几个", "几点", "哪天", "哪一天", "我们", "你们", "他们",
    "她们", "它们", "这个", "那个", "这些", "那些", "现在", "这里", "那里",
    "什么", "吗", "呢", "吧", "啊", "呀", "的", "了", "是", "在", "和", "与",
    "就", "也", "都", "还", "这", "那", "有", "我", "你", "他", "她", "它",
    "们", "请", "把", "被", "给", "让", "对", "里", "谁", "几", "哪", "怎"
].sorted { $0.count > $1.count }

// MARK: - Verifiable on-device meaning route

/// Deterministic multilingual concept lexicon used by the natural-language
/// Ask route. This is deliberately a pragmatic, verifiable alternative to
/// Apple's `NLContextualEmbedding`: it needs no model asset, no download and
/// no network, works identically on every device and can be checked on a host.
/// Coverage is bounded to the concepts listed here (English, Mandarin and
/// Malay/Indonesian terms plus one related-concept hop); words outside the
/// list fall back to exact/stem matching, and the UI says so.
fileprivate enum AskMeaningLexicon {
    struct Entry {
        let id: String
        let label: String
        let terms: [String]
    }

    static let languages = ["en", "zh", "ms"]

    static let entries: [Entry] = [
        Entry(id: "decision", label: "decision", terms: [
            "decide", "decided", "decides", "deciding", "decision", "decisions",
            "agree", "agreed", "agreement", "approve", "approved", "approval",
            "choose", "chose", "chosen", "pick", "picked", "settle", "settled",
            "conclude", "concluded", "决定", "确定", "拍板", "同意", "批准",
            "敲定", "定了", "putus", "keputusan", "setuju"
        ]),
        Entry(id: "change", label: "change or reversal", terms: [
            "change", "changed", "changes", "changing", "instead", "actually",
            "reverse", "reversed", "reversal", "revise", "revised", "revision",
            "update", "updated", "switch", "switched", "cancel", "cancelled",
            "canceled", "override", "overridden", "改成", "改为", "变更", "改变",
            "改了", "调整", "取消", "反过来", "推翻", "不再", "后来", "ubah",
            "tukar", "batal"
        ]),
        Entry(id: "keep", label: "keep", terms: [
            "keep", "keeps", "kept", "keeping", "retain", "retained", "maintain",
            "stays", "stay", "保留", "保持", "继续用", "留下", "simpan", "kekal"
        ]),
        Entry(id: "remove", label: "remove", terms: [
            "remove", "removed", "removes", "delete", "deleted", "drop",
            "dropped", "cut", "cutting", "移除", "删除", "去掉", "拿掉", "删掉",
            "hapus", "buang"
        ]),
        Entry(id: "launch", label: "launch or release", terms: [
            "launch", "launched", "launching", "release", "released", "ship",
            "shipped", "shipping", "rollout", "go live", "milestone", "上线",
            "发布", "推出", "交付", "上市", "lancar", "lepas"
        ]),
        Entry(id: "deadline", label: "deadline or schedule", terms: [
            "deadline", "deadlines", "due", "timeline", "schedule", "scheduled",
            "calendar", "by when", "截止", "期限", "到期", "时间表", "日程",
            "tarikh akhir", "jadual"
        ]),
        Entry(id: "meeting", label: "meeting or discussion", terms: [
            "meeting", "meetings", "call", "calls", "sync", "standup",
            "discussion", "discussions", "talk", "conversation", "conversations",
            "会议", "开会", "讨论", "聊", "通话", "mesyuarat", "bincang"
        ]),
        Entry(id: "cost", label: "price, cost or budget", terms: [
            "budget", "budgets", "cost", "costs", "price", "prices", "pricing",
            "expensive", "cheap", "spend", "spent", "spending", "fee", "fees",
            "quote", "quotation", "预算", "成本", "价格", "价钱", "费用", "报价",
            "bajet", "kos", "harga"
        ]),
        Entry(id: "customer", label: "customer or client", terms: [
            "customer", "customers", "client", "clients", "account", "accounts",
            "buyer", "buyers", "客户", "顾客", "甲方", "pelanggan", "klien"
        ]),
        Entry(id: "hiring", label: "hiring or onboarding", terms: [
            "hire", "hiring", "hired", "recruit", "recruiting", "recruitment",
            "onboard", "onboarding", "headcount", "candidate", "candidates",
            "招聘", "招人", "入职", "人手", "面试", "ambil kerja", "temuduga"
        ]),
        Entry(id: "task", label: "task or action item", terms: [
            "task", "tasks", "todo", "todos", "to-do", "to-dos", "action item",
            "action items", "follow up", "follow-up", "followups", "assigned",
            "assignment", "commitment", "commitments", "checklist", "待办", "任务",
            "行动项", "跟进", "承诺", "tugasan", "tindakan", "senarai semak"
        ]),
        Entry(id: "bug", label: "bug or issue", terms: [
            "bug", "bugs", "issue", "issues", "problem", "problems", "error",
            "errors", "crash", "crashes", "broken", "fix", "fixed", "fixing",
            "故障", "错误", "漏洞", "问题", "修复", "坏了", "masalah", "rosak",
            "baiki", "pepijat"
        ]),
        Entry(id: "design", label: "design or interface", terms: [
            "design", "designs", "ui", "ux", "mockup", "mockups", "prototype",
            "wireframe", "interface", "button", "buttons", "screen", "screens",
            "设计", "界面", "按钮", "原型", "稿", "reka bentuk", "butang", "skrin"
        ]),
        Entry(id: "demo", label: "demo or presentation", terms: [
            "demo", "demos", "demonstration", "present", "presentation", "pitch",
            "deck", "slides", "汇报", "演示", "展示", "幻灯片", "路演", "tunjuk",
            "bentang"
        ]),
        Entry(id: "api", label: "API or technical integration", terms: [
            "api", "apis", "endpoint", "endpoints", "backend", "server", "servers",
            "database", "integration", "integrations", "sdk", "接口", "后端",
            "服务器", "数据库", "集成", "integrasi", "pelayan", "pangkalan data"
        ]),
        Entry(id: "export", label: "export or share", terms: [
            "export", "exports", "exported", "sharing", "share sheet", "导出",
            "分享", "共享", "eksport", "kongsi"
        ]),
        Entry(id: "test", label: "test or verification", terms: [
            "test", "tests", "testing", "tested", "qa", "verify", "verified",
            "verification", "检查", "测试", "验证", "质检", "ujian", "uji", "semak"
        ]),
        Entry(id: "battery", label: "battery or charging", terms: [
            "battery", "batteries", "power", "charging", "charge", "charger",
            "电池", "电量", "充电", "续航", "bateri", "cas"
        ]),
        Entry(id: "audio", label: "audio or recording", terms: [
            "microphone", "mic", "audio", "sound", "recorder", "recording",
            "recordings", "transcript", "transcripts", "transcription",
            "麦克风", "录音", "音频", "声音", "转写", "文字稿", "mikrofon",
            "rakaman", "bunyi", "transkrip"
        ]),
        Entry(id: "product", label: "product or app", terms: [
            "product", "products", "app", "apps", "application", "feature",
            "features", "platform", "产品", "应用", "功能", "平台", "produk",
            "aplikasi", "ciri"
        ]),
        Entry(id: "plan", label: "plan or strategy", terms: [
            "plan", "plans", "planned", "planning", "strategy", "roadmap",
            "roadmaps", "goal", "goals", "okr", "okrs", "project", "projects",
            "计划", "规划", "方案", "战略", "路线图", "目标", "项目", "rancang",
            "pelan", "strategi", "projek"
        ]),
        Entry(id: "production", label: "production or manufacturing", terms: [
            "production", "manufacturing", "manufacture", "produce", "factory",
            "生产", "制造", "工厂", "量产", "pengeluaran", "kilang", "produksi"
        ]),
        Entry(id: "risk", label: "risk or blocker", terms: [
            "risk", "risks", "blocker", "blockers", "blocked", "concern",
            "concerns", "风险", "阻碍", "卡住", "隐患", "risiko", "halangan"
        ]),
        Entry(id: "delay", label: "delay or postpone", terms: [
            "delay", "delayed", "delays", "postpone", "postponed", "slip",
            "slipped", "late", "推迟", "延期", "延误", "拖", "lewat", "tangguh"
        ]),
        Entry(id: "early", label: "earlier or bring forward", terms: [
            "early", "earlier", "ahead", "sooner", "提前", "早点", "awal"
        ]),
        Entry(id: "payment", label: "payment or invoice", terms: [
            "invoice", "invoices", "payment", "payments", "pay", "paid",
            "billing", "refund", "refunds", "revenue", "sales", "发票", "付款",
            "支付", "退款", "收入", "销售", "营收", "invois", "bayaran", "jualan"
        ]),
        Entry(id: "contract", label: "contract or legal", terms: [
            "contract", "contracts", "legal", "terms", "nda", "compliance",
            "policy", "合同", "协议", "法律", "合规", "条款", "kontrak",
            "perjanjian", "undang-undang"
        ]),
        Entry(id: "travel", label: "travel or trip", terms: [
            "trip", "trips", "travel", "flight", "flights", "hotel", "visit",
            "onsite", "offsite", "出差", "旅行", "航班", "酒店", "拜访",
            "perjalanan", "penerbangan", "lawatan"
        ]),
        Entry(id: "food", label: "food or coffee", terms: [
            "lunch", "dinner", "breakfast", "food", "eat", "restaurant",
            "coffee", "kopi", "tea", "午饭", "晚饭", "吃饭", "餐厅", "咖啡",
            "makan", "restoran", "makanan"
        ]),
        Entry(id: "privacy", label: "privacy or security", terms: [
            "privacy", "security", "permission", "permissions", "consent",
            "safe", "safety", "lock", "locked", "隐私", "安全", "权限", "同意",
            "privasi", "keselamatan", "kebenaran"
        ]),
        Entry(id: "performance", label: "performance or speed", terms: [
            "performance", "speed", "slow", "fast", "latency", "load",
            "optimize", "optimise", "optimization", "性能", "速度", "慢", "快",
            "延迟", "优化", "prestasi", "laju", "lambat"
        ]),
        Entry(id: "feedback", label: "feedback or review", terms: [
            "feedback", "review", "reviews", "reviewed", "retrospective",
            "retro", "critique", "反馈", "评审", "复盘", "回顾", "maklum balas",
            "semakan"
        ]),
        Entry(id: "idea", label: "idea or suggestion", terms: [
            "idea", "ideas", "suggest", "suggested", "suggestion", "suggestions",
            "proposal", "proposals", "propose", "proposed", "recommend",
            "recommendation", "建议", "提议", "想法", "cadangan"
        ]),
        Entry(id: "requirement", label: "requirement or scope", terms: [
            "requirement", "requirements", "scope", "spec", "specs",
            "specification", "需求", "规格", "范围", "keperluan", "skop"
        ]),
        Entry(id: "support", label: "support or help", terms: [
            "support", "help", "assist", "ticket", "tickets", "支持", "帮助",
            "客服", "sokongan", "bantuan"
        ]),
        Entry(id: "marketing", label: "marketing or campaign", terms: [
            "marketing", "campaign", "campaigns", "brand", "branding", "ads",
            "social", "营销", "市场", "品牌", "广告", "pemasaran", "jenama",
            "kempen", "iklan"
        ]),
        Entry(id: "data", label: "data or report", terms: [
            "data", "report", "reports", "analytics", "metrics", "dashboard",
            "numbers", "报告", "报表", "指标", "分析", "laporan", "analitik"
        ]),
        Entry(id: "research", label: "research or user interview", terms: [
            "user", "users", "research", "interview", "interviews", "survey",
            "survey", "用户", "调研", "访谈", "问卷", "pengguna", "kajian",
            "temu bual"
        ]),
        Entry(id: "office", label: "office or room", terms: [
            "office", "desk", "room", "building", "workspace", "办公室",
            "会议室", "工位", "pejabat", "bilik"
        ]),
        Entry(id: "ownership", label: "owner or responsibility", terms: [
            "owner", "owners", "owns", "owned", "responsibility", "responsible",
            "in charge", "who is doing", "负责人", "负责", "归属", "谁做",
            "pemilik", "bertanggungjawab", "tanggungjawab"
        ]),
        Entry(id: "team", label: "team or colleagues", terms: [
            "team", "teams", "colleague", "colleagues", "teammate", "teammates",
            "团队", "同事", "组员", "pasukan", "rakan sekerja"
        ])
    ]

    static let related: [String: [String]] = [
        "decision": ["change", "plan"],
        "change": ["decision", "delay", "keep", "remove"],
        "keep": ["decision", "change"],
        "remove": ["change", "keep"],
        "launch": ["deadline", "plan", "product"],
        "deadline": ["delay", "plan", "launch"],
        "meeting": ["decision", "task"],
        "cost": ["payment", "decision"],
        "customer": ["meeting", "feedback", "requirement"],
        "hiring": ["task", "team"],
        "task": ["ownership", "deadline", "commitment"],
        "bug": ["test", "risk", "performance"],
        "design": ["feedback", "demo", "product"],
        "demo": ["feedback", "product", "launch"],
        "api": ["product", "bug", "requirement"],
        "export": ["design", "product"],
        "test": ["bug", "feedback"],
        "battery": ["product", "test"],
        "audio": ["product", "privacy"],
        "product": ["launch", "design", "plan"],
        "plan": ["decision", "deadline", "production"],
        "production": ["plan", "launch", "delay"],
        "risk": ["delay", "bug"],
        "delay": ["deadline", "launch"],
        "payment": ["cost", "contract"],
        "contract": ["privacy", "payment"],
        "feedback": ["decision", "design"],
        "idea": ["decision", "plan"],
        "requirement": ["plan", "product"],
        "marketing": ["launch", "customer"],
        "data": ["test", "feedback"],
        "research": ["customer", "feedback"],
        "ownership": ["task", "team"],
        "team": ["hiring", "task"]
    ]

    static let labelByID: [String: String] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.id, $0.label) }
    )

    static let singleTerms: [String: String] = {
        var map: [String: String] = [:]
        for entry in entries {
            for raw in entry.terms {
                let term = askFold(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty, !askHasCJK(term), !term.contains(" ") else { continue }
                if map[term] == nil { map[term] = entry.id }
            }
        }
        return map
    }()

    static let phraseTerms: [(String, String)] = {
        var list: [(String, String)] = []
        for entry in entries {
            for raw in entry.terms {
                let term = askFold(raw).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !askHasCJK(term), term.contains(" ") else { continue }
                list.append((term, entry.id))
            }
        }
        return list.sorted { $0.0.count > $1.0.count }
    }()

    static let cjkTerms: [(String, String)] = {
        var list: [(String, String)] = []
        for entry in entries {
            for raw in entry.terms {
                let term = askFold(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty, askHasCJK(term) else { continue }
                list.append((term, entry.id))
            }
        }
        return list.sorted { $0.0.count > $1.0.count }
    }()

    static func concept(forLatinToken token: String) -> String? {
        if let direct = singleTerms[token] { return direct }
        let stem = askStem(token)
        if stem != token, let viaStem = singleTerms[stem] { return viaStem }
        for suffix in ["s", "es", "ed", "d", "ing"] {
            if let hit = singleTerms[token + suffix] { return hit }
            if token.hasSuffix(suffix), token.count > suffix.count + 2,
               let hit = singleTerms[String(token.dropLast(suffix.count))] {
                return hit
            }
            if token.hasSuffix("e"), let hit = singleTerms[String(token.dropLast()) + suffix] {
                return hit
            }
        }
        return nil
    }

    /// Direct concepts (weight 1.0) plus one related-concept hop (0.4) for
    /// folded text. Direct concepts are the only ones that can make a passage
    /// eligible or cover a topic concept; related ones only refine ranking.
    static func concepts(inFolded folded: String) -> (direct: Set<String>, all: [String: Float], labels: [String]) {
        var direct = Set<String>()
        let tokens = askTokens(in: folded)
        for token in tokens.latin {
            if let concept = concept(forLatinToken: token) { direct.insert(concept) }
        }
        let latinPadded = " "
            + folded.split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
                .joined(separator: " ")
            + " "
        for (phrase, concept) in phraseTerms where latinPadded.contains(" " + phrase + " ") {
            direct.insert(concept)
        }
        if askHasCJK(folded) {
            for run in askCJKRuns(folded) {
                let scan = askCJKLexiconScan(run)
                for item in scan.terms { direct.insert(item.concept) }
            }
        }
        var all: [String: Float] = [:]
        for id in direct { all[id] = 1.0 }
        for id in direct {
            for rel in related[id] ?? [] where all[rel] == nil {
                all[rel] = 0.4
            }
        }
        let labels = entries.filter { direct.contains($0.id) }.map(\.label)
        return (direct, all, labels)
    }
}

/// Scans one contiguous CJK run left to right: longest stop-phrase or concept
/// term first; everything else becomes residual (unknown) text.
fileprivate func askCJKLexiconScan(_ run: String) -> (terms: [(term: String, concept: String)], residual: String) {
    let chars = Array(run)
    var index = 0
    var terms: [(term: String, concept: String)] = []
    var residual = ""
    while index < chars.count {
        let remaining = String(chars[index...])
        if let stop = askCJKStopwords.first(where: { remaining.hasPrefix($0) }) {
            residual.append(" ")
            index += stop.count
            continue
        }
        if let match = AskMeaningLexicon.cjkTerms.first(where: { remaining.hasPrefix($0.0) }) {
            terms.append((term: match.0, concept: match.1))
            residual.append(" ")
            index += match.0.count
            continue
        }
        residual.append(chars[index])
        index += 1
    }
    return (terms, residual)
}

// MARK: - Ask query analysis and shared index

fileprivate struct AskPlanTerm: Equatable, Sendable {
    let value: String
    let variants: [String]
    let concepts: [String]
    let isCJK: Bool
    var isUnknown: Bool { concepts.isEmpty }
}

fileprivate struct AskAnalysis: Sendable {
    var foldedQuery: String
    var terms: [AskPlanTerm]
    var unknownTerms: [AskPlanTerm]
    var directConcepts: Set<String>
    var relatedWeights: [String: Float]
    var conceptLabels: [String]
    var topicConcepts: Set<String>
    var vocabPhrases: [String]
    var vocabMatchSpellings: [String]
    var projectAliases: [String]
    var exactPhrases: [String]
    var hardTerms: [String]
    var detectedPeople: [String]
    var hasContentWords: Bool
}

fileprivate struct AskIndexedDoc: Sendable {
    let key: String
    let kind: SearchHitKind
    let source: MemoryLink
    let segmentID: String?
    let title: String
    let rawText: String
    let taskText: String?
    let timestamp: String?
    let locale: String?
    let occurredAt: Date?
    let meetingID: UUID?
    let linkedMeetingIDs: Set<UUID>
    let lineIndex: Int
    let order: Int
    let factInfo: FactHitInfo?
    let taskInfo: TaskHitInfo?
    let literalText: String
    let analysisText: String
    let titleFolded: String
    let tokens: Set<String>
    let stems: Set<String>
    let concepts: [String: Float]
    let directConcepts: Set<String>
    /// Body-only analysis (rawText without the meeting/note title or task
    /// label). Subject-sharing for nearby context evidence uses these so two
    /// unrelated lines of the same meeting never count as sharing a subject
    /// merely because they carry the same title.
    let bodyText: String
    let bodyTokens: Set<String>
    let bodyStems: Set<String>
    let bodyConcepts: Set<String>
    let peopleText: String
    let hasChangeMarker: Bool
}

fileprivate struct AskSearchIndex: Sendable {
    let docs: [AskIndexedDoc]
    let vocabulary: [VocabularyEntry]
    let knownPeople: [String]
    let vocabularyEquivalents: [String: [String]]
}

/// Immutable, reusable Ask index built from one library revision. Opaque to
/// callers: question, filter, scope, date and model changes reuse it; any
/// transcript, note, fact or task change bumps the library revision and
/// invalidates it. Pure and Sendable, so it can be built off the main actor.
struct PreparedAskIndex: Sendable {
    fileprivate let index: AskSearchIndex
}

fileprivate struct AskCandidate: Sendable {
    let doc: AskIndexedDoc
    let score: Int
    let lexicalTermMatches: Int
    let directMatches: Int
    let meaningOnly: Bool
}

fileprivate func askExpandWithVocabulary(_ folded: String, index: AskSearchIndex) -> (expanded: String, extra: [String]) {
    var extra: [String] = []
    for entry in PersonalVocabulary.sanitized(index.vocabulary) {
        for form in [entry.alias, entry.canonical] {
            let foldedForm = askFold(form).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !foldedForm.isEmpty, askContainsPhrase(folded, foldedForm) else { continue }
            let key = form.lowercased()
            for other in index.vocabularyEquivalents[key] ?? [] {
                let foldedOther = askFold(other)
                guard !foldedOther.isEmpty,
                      !extra.contains(foldedOther),
                      foldedOther != foldedForm
                else { continue }
                extra.append(foldedOther)
            }
        }
    }
    guard !extra.isEmpty else { return (expanded: folded, extra: []) }
    return (expanded: folded + " " + extra.joined(separator: " "), extra: extra)
}

/// Quoted phrases ("…", “…”, 「…」) in the query, verbatim without quotes.
fileprivate func askQuotedPhrases(in text: String) -> [String] {
    var result: [String] = []
    let pairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("「", "」"), ("『", "』")]
    let chars = Array(text)
    for (open, close) in pairs {
        var index = 0
        while index < chars.count {
            guard chars[index] == open else { index += 1; continue }
            var end = index + 1
            var body = ""
            var found = false
            while end < chars.count {
                if chars[end] == close {
                    found = true
                    break
                }
                body.append(chars[end])
                end += 1
            }
            if found {
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                index = end + 1
            } else {
                index += 1
            }
        }
    }
    return result
}

/// Exact terms that must be respected: quoted phrases, codes/numbers with
/// digits, and short all-caps acronyms. Returned folded, deduplicated in order.
fileprivate func askHardTerms(in text: String) -> [String] {
    var result: [String] = []
    func add(_ raw: String) {
        let folded = askFold(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty, !result.contains(folded) else { return }
        result.append(folded)
    }
    for quoted in askQuotedPhrases(in: text) { add(quoted) }

    // Codes and numbers: runs of letters/digits joined by . _ - / inside one
    // token (MGL-001, v2.1, 300ms, 49, Q4).
    let chars = Array(text)
    var index = 0
    while index < chars.count {
        let ch = chars[index]
        guard ch.isASCII, ch.isLetter || ch.isNumber else {
            index += 1
            continue
        }
        var token = ""
        while index < chars.count {
            let current = chars[index]
            if current.isASCII && (current.isLetter || current.isNumber) {
                token.append(current)
                index += 1
            } else if "-_. /".contains(current), !token.isEmpty,
                      index + 1 < chars.count,
                      chars[index + 1].isASCII,
                      chars[index + 1].isLetter || chars[index + 1].isNumber {
                // keep hyphen/underscore/dot/slash inside a code; a space
                // separates words and is not folded into the code.
                if current == " " { break }
                token.append(current)
                index += 1
            } else {
                break
            }
        }
        if token.contains(where: \.isNumber) {
            add(token)
        } else if token.count >= 2, token.count <= 6,
                  token == token.uppercased(),
                  token.contains(where: { "AEIOU".contains($0) }) == false || token.count <= 4 {
            let lower = token.lowercased()
            if !askStopwords.contains(lower) { add(token) }
        }
    }
    return result
}

fileprivate func askDetectPeople(in foldedText: String, index: AskSearchIndex) -> [String] {
    var detected: [String] = []
    var seen = Set<String>()
    for name in index.knownPeople {
        let folded = askFold(name)
        guard !folded.isEmpty, !seen.contains(folded) else { continue }
        if askContainsPhrase(foldedText, folded) {
            seen.insert(folded)
            detected.append(name)
        }
    }
    return detected
}

/// Analyzes one question (date words already removed, optional follow-up
/// anchors already appended) into terms, unknown terms, concepts, exact terms,
/// people and vocabulary-alias interpretations.
fileprivate func askAnalyze(question: String, contentQuery: String, index: AskSearchIndex) -> AskAnalysis {
    let foldedRaw = askFold(question)

    // Known people are interpreted as a people constraint and removed from
    // the lexical term requirement (their names live in meeting metadata too).
    let detectedPeople = askDetectPeople(in: foldedRaw, index: index)
    var working = foldedRaw
    for name in index.knownPeople.sorted(by: { $0.count > $1.count }) {
        let foldedName = askFold(name)
        if askContainsPhrase(working, foldedName) {
            working = askRemovingPhrase(working, foldedName)
        }
    }
    working = working.split(whereSeparator: \.isWhitespace).joined(separator: " ")

    // Personal vocabulary: every matched alias/canonical inside the question
    // widens matching to the other spellings (project/person/product aliases).
    var vocabPhrases: [String] = []
    var vocabMatchSpellings: [String] = []
    var projectAliases: [String] = []
    var extras: [String] = []
    let cleanVocabulary = PersonalVocabulary.sanitized(index.vocabulary)
    for entry in cleanVocabulary {
        for form in [entry.alias, entry.canonical] {
            let foldedForm = askFold(form).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !foldedForm.isEmpty, askContainsPhrase(working, foldedForm) else { continue }
            let key = form.lowercased()
            let others = index.vocabularyEquivalents[key] ?? []
            if !vocabMatchSpellings.contains(form) { vocabMatchSpellings.append(form) }
            if !vocabPhrases.contains(foldedForm) { vocabPhrases.append(foldedForm) }
            for other in others {
                let foldedOther = askFold(other)
                if !foldedOther.isEmpty, !vocabPhrases.contains(foldedOther) {
                    vocabPhrases.append(foldedOther)
                }
                if !extras.contains(foldedOther), foldedOther != foldedForm {
                    extras.append(foldedOther)
                }
            }
            let sameSpelling = entry.alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                == entry.canonical.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !sameSpelling, !others.isEmpty {
                let display = "\(form) → \(others.joined(separator: " / "))"
                if !projectAliases.contains(display) { projectAliases.append(display) }
            }
            break
        }
    }

    let expanded = extras.isEmpty ? working : working + " " + extras.joined(separator: " ")
    let lex = AskMeaningLexicon.concepts(inFolded: expanded)

    var terms: [AskPlanTerm] = []
    var seenTermKeys = Set<String>()
    func appendTerm(_ term: AskPlanTerm) {
        let key = (term.isCJK ? "c:" : "l:") + term.value
        guard seenTermKeys.insert(key).inserted else { return }
        terms.append(term)
    }

    let tokens = askTokens(in: expanded)
    for token in tokens.latin {
        guard !askStopwords.contains(token) else { continue }
        if token.count < 2, !token.contains(where: \.isNumber) { continue }
        let variantRaw = index.vocabularyEquivalents[token] ?? []
        var variantTokens: [String] = []
        for spelling in variantRaw {
            let other = askFold(spelling)
            for part in askTokens(in: other).latin where part != token && !variantTokens.contains(part) {
                variantTokens.append(part)
            }
        }
        var concepts = Set<String>()
        if let concept = AskMeaningLexicon.concept(forLatinToken: token) { concepts.insert(concept) }
        for variant in variantTokens {
            if let concept = AskMeaningLexicon.concept(forLatinToken: variant) { concepts.insert(concept) }
        }
        appendTerm(AskPlanTerm(
            value: token,
            variants: variantTokens.sorted(),
            concepts: concepts.sorted(),
            isCJK: false
        ))
    }
    if askHasCJK(expanded) {
        for run in askCJKRuns(expanded) {
            let scan = askCJKLexiconScan(run)
            for item in scan.terms {
                appendTerm(AskPlanTerm(value: item.term, variants: [], concepts: [item.concept], isCJK: true))
            }
            for chunk in scan.residual.split(whereSeparator: \.isWhitespace).map(String.init) where !chunk.isEmpty {
                appendTerm(AskPlanTerm(value: chunk, variants: [], concepts: [], isCJK: true))
            }
        }
    }

    let unknown = terms.filter(\.isUnknown)

    // Topic concepts come from content terms that are not generic question
    // verbs ("what did we decide…" does not make "decision" the topic) and
    // not alias spellings (an alias is enforced through its expansion instead).
    let vocabLatinTokens = Set(vocabMatchSpellings.flatMap { askTokens(in: askFold($0)).latin })
    var topic = Set<String>()
    for term in terms where !term.concepts.isEmpty {
        if !term.isCJK, askGenericQuestionTokens.contains(term.value) { continue }
        if askFollowUpPronouns.contains(term.value) { continue }
        if vocabLatinTokens.contains(term.value) { continue }
        if vocabMatchSpellings.contains(where: { askFold($0).contains(term.value) }) { continue }
        for concept in term.concepts { topic.insert(concept) }
    }

    // Exact terms from the question with date words removed.
    let cleanedContent = contentQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let quoted = askQuotedPhrases(in: cleanedContent)
    let hard = askHardTerms(in: cleanedContent)
    var exactPhrases: [String] = []
    for phrase in quoted where !exactPhrases.contains(phrase) { exactPhrases.append(phrase) }

    return AskAnalysis(
        foldedQuery: working,
        terms: terms,
        unknownTerms: unknown,
        directConcepts: lex.direct,
        relatedWeights: lex.all,
        conceptLabels: lex.labels,
        topicConcepts: topic,
        vocabPhrases: vocabPhrases,
        vocabMatchSpellings: vocabMatchSpellings,
        projectAliases: projectAliases,
        exactPhrases: exactPhrases,
        hardTerms: hard,
        detectedPeople: detectedPeople,
        hasContentWords: !terms.isEmpty
    )
}

fileprivate func askBuildIndex(
    meetings: [MeetingRecord],
    notes: [NoteRecord],
    vocabulary: [VocabularyEntry],
    facts: [MemoryFact]
) -> AskSearchIndex {
    let cleanVocabulary = PersonalVocabulary.sanitized(vocabulary)
    let equivalents = PersonalVocabulary.equivalents(from: cleanVocabulary)
    var docs: [AskIndexedDoc] = []
    var order = 0

    // People haystacks per meeting: stored person references, confirmed
    // speaker labels and all segment text (the same evidence the people
    // filter uses, never inferred attendance).
    var meetingPeopleText: [UUID: String] = [:]
    for meeting in meetings {
        var parts: [String] = []
        parts.append(contentsOf: (meeting.personReferences ?? []).map(\.displayName))
        parts.append(contentsOf: (meeting.speakerNames ?? [:]).values)
        parts.append(contentsOf: meeting.segments.map(\.text))
        meetingPeopleText[meeting.id] = askFold(parts.joined(separator: " \n "))
    }
    var notePeopleText: [UUID: String] = [:]
    for note in notes {
        var parts = [note.title, note.body]
        for link in note.links where link.kind == .meeting {
            if let linked = meetingPeopleText[link.id] { parts.append(linked) }
        }
        notePeopleText[note.id] = askFold(parts.joined(separator: " \n "))
    }

    func makeDoc(
        key: String,
        kind: SearchHitKind,
        source: MemoryLink,
        segmentID: String?,
        title: String,
        rawText: String,
        taskText: String?,
        timestamp: String?,
        locale: String?,
        occurredAt: Date?,
        meetingID: UUID?,
        linkedMeetingIDs: Set<UUID>,
        lineIndex: Int,
        factInfo: FactHitInfo?,
        taskInfo: TaskHitInfo?,
        peopleText: String
    ) -> AskIndexedDoc {
        let literal = askFold([title, taskText ?? "", rawText].joined(separator: " \n "))
        let expanded = askExpandWithVocabulary(literal, index: AskSearchIndex(
            docs: [], vocabulary: cleanVocabulary, knownPeople: [], vocabularyEquivalents: equivalents
        )).expanded
        let tokens = askTokens(in: expanded)
        let allTokens = Set(tokens.latin + tokens.cjk)
        let stems = Set(tokens.latin.map(askStem))
        let lex = AskMeaningLexicon.concepts(inFolded: expanded)
        // Body-only fields: raw segment/note/fact/task text without the
        // record title, used only for subject-sharing in nearby context.
        let bodyFolded = askFold(rawText)
        let bodyExpanded = askExpandWithVocabulary(bodyFolded, index: AskSearchIndex(
            docs: [], vocabulary: cleanVocabulary, knownPeople: [], vocabularyEquivalents: equivalents
        )).expanded
        let bodyRawTokens = askTokens(in: bodyExpanded)
        let bodyTokenSet = Set(bodyRawTokens.latin + bodyRawTokens.cjk)
        let bodyStemSet = Set(bodyRawTokens.latin.map(askStem))
        let bodyDirectConcepts = AskMeaningLexicon.concepts(inFolded: bodyExpanded).direct
        return AskIndexedDoc(
            key: key,
            kind: kind,
            source: source,
            segmentID: segmentID,
            title: title,
            rawText: rawText,
            taskText: taskText,
            timestamp: timestamp,
            locale: locale,
            occurredAt: occurredAt,
            meetingID: meetingID,
            linkedMeetingIDs: linkedMeetingIDs,
            lineIndex: lineIndex,
            order: order,
            factInfo: factInfo,
            taskInfo: taskInfo,
            literalText: literal,
            analysisText: expanded,
            titleFolded: askFold(title),
            tokens: allTokens,
            stems: stems,
            concepts: lex.all,
            directConcepts: lex.direct,
            bodyText: bodyExpanded,
            bodyTokens: bodyTokenSet,
            bodyStems: bodyStemSet,
            bodyConcepts: bodyDirectConcepts,
            peopleText: askFold(peopleText),
            hasChangeMarker: MemorySearch.askHasChangeMarker(rawText)
        )
    }

    for meeting in meetings {
        let peopleText = meetingPeopleText[meeting.id] ?? askFold(meeting.title)
        let linked: Set<UUID> = [meeting.id]
        for segment in meeting.segments {
            let occurred = SearchOccurrence.date(of: segment, in: meeting)
            docs.append(makeDoc(
                key: "t:\(meeting.id.uuidString):\(segment.id)",
                kind: .transcript,
                source: MemoryLink(kind: .meeting, id: meeting.id),
                segmentID: segment.id,
                title: meeting.title,
                rawText: segment.text,
                taskText: nil,
                timestamp: segment.timestamp,
                locale: segment.locale,
                occurredAt: occurred,
                meetingID: meeting.id,
                linkedMeetingIDs: linked,
                lineIndex: segment.lineIndex,
                factInfo: nil,
                taskInfo: nil,
                peopleText: peopleText
            ))
            order += 1
        }
    }

    for note in notes {
        let peopleText = notePeopleText[note.id] ?? askFold(note.title + " " + note.body)
        let linked = Set(note.links.filter { $0.kind == .meeting }.map(\.id))
        docs.append(makeDoc(
            key: "n:\(note.id.uuidString)",
            kind: .note,
            source: MemoryLink(kind: .note, id: note.id),
            segmentID: nil,
            title: note.title,
            rawText: note.body,
            taskText: nil,
            timestamp: note.modifiedAt.formatted(date: .abbreviated, time: .shortened),
            locale: nil,
            occurredAt: note.modifiedAt,
            meetingID: nil,
            linkedMeetingIDs: linked,
            lineIndex: 0,
            factInfo: nil,
            taskInfo: nil,
            peopleText: peopleText
        ))
        order += 1
    }

    for fact in facts {
        if Task.isCancelled { break }
        guard fact.state != .rejected else { continue }
        let text = fact.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { continue }
        let info = MemorySearch.askFactInfo(for: fact, meetings: meetings, notes: notes)
        let source = info.provenance?.link ?? MemoryLink(kind: .note, id: fact.id)
        var linked: Set<UUID> = []
        var peopleText = text + " " + (info.sourceTitle ?? "")
        if let provenance = info.provenance {
            if provenance.kind == .meeting {
                linked.insert(provenance.recordID)
                peopleText += " " + (meetingPeopleText[provenance.recordID] ?? "")
            } else {
                if let note = notes.first(where: { $0.id == provenance.recordID }) {
                    linked.formUnion(note.links.filter { $0.kind == .meeting }.map(\.id))
                    peopleText += " " + (notePeopleText[note.id] ?? "")
                }
            }
        }
        docs.append(makeDoc(
            key: "f:\(fact.id.uuidString)",
            kind: .fact,
            source: source,
            segmentID: info.provenance?.segmentID,
            title: info.sourceTitle ?? "Manual memory",
            rawText: text,
            taskText: nil,
            timestamp: fact.updatedAt.formatted(date: .abbreviated, time: .shortened),
            locale: nil,
            occurredAt: MemorySearch.askFactOccurrence(fact, meetings: meetings, notes: notes),
            meetingID: info.provenance?.kind == .meeting ? info.provenance?.recordID : nil,
            linkedMeetingIDs: linked,
            lineIndex: 0,
            factInfo: info,
            taskInfo: nil,
            peopleText: peopleText
        ))
        order += 1
    }

    for meeting in meetings {
        let peopleText = meetingPeopleText[meeting.id] ?? askFold(meeting.title)
        let linked: Set<UUID> = [meeting.id]
        for item in meeting.actionItems ?? [] {
            let display = MemorySearch.askTaskDisplayText(item)
            guard !display.isEmpty || !item.sourceText.isEmpty else { continue }
            let segment = meeting.segments.first(where: { $0.id == item.sourceID })
            let current = segment.map { $0.text == item.sourceText } ?? false
            let raw = segment?.text ?? item.sourceText
            let info = TaskHitInfo(
                id: item.id,
                owner: askTrimmedOrNil(item.owner),
                due: askTrimmedOrNil(item.due),
                confirmed: item.confirmed,
                completed: item.isCompleted,
                evidence: item.evidence,
                sourceText: item.sourceText,
                provenanceIsCurrent: current
            )
            let occurred = segment.map { SearchOccurrence.date(of: $0, in: meeting) } ?? meeting.createdAt
            docs.append(makeDoc(
                key: "k:\(item.id.uuidString)",
                kind: .task,
                source: MemoryLink(kind: .meeting, id: meeting.id),
                segmentID: item.sourceID,
                title: meeting.title,
                rawText: raw,
                taskText: display,
                timestamp: segment?.timestamp,
                locale: segment?.locale,
                occurredAt: occurred,
                meetingID: meeting.id,
                linkedMeetingIDs: linked,
                lineIndex: segment?.lineIndex ?? 0,
                factInfo: nil,
                taskInfo: info,
                peopleText: peopleText
            ))
            order += 1
        }
    }

    // Known people: stored person references and confirmed speaker names,
    // widened through the personal vocabulary when an alias names a person.
    var peopleList: [String] = []
    var peopleSeen = Set<String>()
    func appendPerson(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        let key = trimmed.lowercased()
        guard !peopleSeen.contains(key) else { return }
        guard !PersonReferenceDerivation.stopwords.contains(key),
              !askStopwords.contains(key)
        else { return }
        peopleSeen.insert(key)
        peopleList.append(trimmed)
        for other in equivalents[key] ?? [] {
            let otherKey = other.lowercased()
            if peopleSeen.insert(otherKey).inserted { peopleList.append(other) }
        }
    }
    for meeting in meetings {
        for reference in meeting.personReferences ?? [] { appendPerson(reference.displayName) }
        for name in (meeting.speakerNames ?? [:]).values { appendPerson(name) }
    }

    return AskSearchIndex(
        docs: docs,
        vocabulary: cleanVocabulary,
        knownPeople: peopleList,
        vocabularyEquivalents: equivalents
    )
}

fileprivate func askTrimmedOrNil(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

fileprivate func askPriorTurn(from priorContext: String?) -> (question: String, answer: String)? {
    guard let priorContext, !priorContext.isEmpty else { return nil }
    let lines = priorContext.split(whereSeparator: \.isNewline).map(String.init)
    var pairs: [(String, String)] = []
    var currentQuestion: String?
    var currentAnswer = ""
    for raw in lines {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("Q:") {
            if let question = currentQuestion { pairs.append((question, currentAnswer)) }
            currentQuestion = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            currentAnswer = ""
        } else if line.hasPrefix("A:") {
            currentAnswer = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
    }
    if let question = currentQuestion { pairs.append((question, currentAnswer)) }
    return pairs.last.map { (question: $0.0, answer: $0.1) }
}

/// Financial vocabulary that keeps an "owe" question out of the obligation
/// task follow-up. Checked on word tokens (so "taxi", "feedback", "form" do
/// not accidentally count as tax/fee/rm) plus explicit multi-word/CJK markers
/// and any digit (amounts).
fileprivate func askOweFinancialMarkers(_ compact: String) -> Bool {
    if compact.contains("how much") { return true }
    if compact.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) {
        return true
    }
    let latinWords: Set<String> = [
        "money", "dollar", "dollars", "cent", "cents", "loan", "loans",
        "mortgage", "bank", "banks", "credit", "tax", "taxes", "rent",
        "interest", "instalment", "installment", "balance", "invoice",
        "invoices", "bill", "bills", "salary", "wage", "wages", "fee", "fees",
        "cost", "costs", "price", "prices", "paid", "payment", "payments",
        "sgd", "usd", "rm", "ringgit"
    ]
    if askTokens(in: compact).latin.contains(where: { latinWords.contains($0) }) {
        return true
    }
    let cjkMarkers = [
        "贷款", "房贷", "利息", "银行", "税", "房租", "账单", "欠款", "多少钱",
        "还多少", "还款", "付款", "费用", "工资"
    ]
    return cjkMarkers.contains(where: { compact.contains($0) })
}

/// Whether a question asks what the user owes a person (an obligation/task
/// follow-up such as "What do I owe her?"), bounded so ordinary financial
/// questions ("How much do I owe on the loan?", "What do I owe the bank?")
/// are never re-routed to tasks or inherit an earlier chat's subject anchors.
fileprivate func askOweObligationQuestion(_ compact: String) -> Bool {
    guard !askOweFinancialMarkers(compact) else { return false }
    let prefixes = [
        "what do i owe", "what do we owe", "what else do i owe",
        "what do i still owe", "what do we still owe"
    ]
    if prefixes.contains(where: { compact == $0 || compact.hasPrefix($0 + " ") }) {
        return true
    }
    let pronounPhrases = [
        "i owe her", "i owe him", "i owe them", "do i owe her", "do i owe him",
        "do i owe them", "we owe her", "we owe him", "we owe them",
        "我欠她", "我欠他", "我欠他们", "欠她什么", "欠他什么", "欠他们什么",
        "我欠"
    ]
    return pronounPhrases.contains(where: { compact.contains($0) })
}

fileprivate func askOweObjectIsPronoun(_ compact: String) -> Bool {
    let patterns = [
        "owe her", "owe him", "owe them", "owe 她", "owe 他", "owe 他们",
        "欠她", "欠他", "欠他们"
    ]
    return patterns.contains(where: { compact.contains($0) })
}

/// Follow-up variant: a pronoun object ("owe her/him/them") or the bare
/// obligation question ("what do I owe?", "what do we still owe?"). A named
/// object is handled as a normal named-person task question without
/// inheriting people/aliases from an earlier unrelated turn.
fileprivate func askOwePronounFollowUpQuestion(_ compact: String) -> Bool {
    guard askOweObligationQuestion(compact) else { return false }
    if askOweObjectIsPronoun(compact) { return true }
    let bare = [
        "what do i owe", "what do we owe", "what else do i owe",
        "what do i still owe", "what do we still owe", "我欠什么"
    ]
    return bare.contains(compact)
}

fileprivate func askIsFollowUpQuestion(_ question: String) -> Bool {
    let folded = askFold(question).trimmingCharacters(in: .whitespacesAndNewlines)
    let compact = folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let stripped = compact.trimmingCharacters(in: .punctuationCharacters)
    if askOwePronounFollowUpQuestion(stripped) { return true }
    let exact = [
        "why", "when", "who", "where", "how", "which", "what", "really", "and",
        "so", "then", "later", "who else", "what else", "anything else",
        "谁", "哪里", "什么时候", "为什么", "怎么", "呢", "还有呢", "后来呢", "然后呢"
    ]
    if exact.contains(stripped) { return true }
    let starters = [
        "and ", "what about", "how about", "what else", "anything else",
        "who else", "where else", "the same", "it ", "they ", "them ", "that ",
        "this ", "those ", "these ", "he ", "she ", "her ", "his ", "there ",
        "then "
    ]
    if starters.contains(where: { compact.hasPrefix($0) }) { return true }
    let cjkStarters = [
        "那", "还有", "后来", "然后", "它", "他", "她", "这个", "那个", "这些",
        "那些", "换成", "同样"
    ]
    if cjkStarters.contains(where: { stripped.hasPrefix($0) }) { return true }
    if stripped.hasSuffix("呢") { return true }
    return false
}

/// Optional same-language semantic reranking using Apple's on-device
/// `NLEmbedding` sentence vectors. Deliberately narrow and honest:
/// - NLEmbedding sentence models are language-specific, so the question and a
///   candidate are only compared when `NLLanguageRecognizer` assigns both the
///   same supported language (English or Simplified Chinese); cross-language
///   matching stays with the deterministic concept lexicon.
/// - Only bounded, already-eligible candidates (top 16) are compared; the
///   route adds a small cosine-distance boost and never invents new evidence,
///   filters or answers on its own.
/// - If the language is unsupported or the system embedding is unavailable
///   (for example on a host platform without the model), it does nothing and
///   the returned note says so; no assets are requested and nothing touches
///   the network.
fileprivate enum AskLocalSentenceRoute {
    struct Outcome {
        let note: String
        let boosts: [String: Int]
    }

    static func rerank(query: String, docs: [AskIndexedDoc]) -> Outcome {
        #if canImport(NaturalLanguage)
        guard #available(macOS 11.0, iOS 14.0, tvOS 14.0, watchOS 7.0, *) else {
            return Outcome(note: "NLEmbedding unavailable on this OS; concept route only", boosts: [:])
        }
        guard !query.isEmpty, !docs.isEmpty else {
            return Outcome(note: "NLEmbedding not needed", boosts: [:])
        }
        guard let queryLanguage = NLLanguageRecognizer.dominantLanguage(for: query),
              queryLanguage == .english || queryLanguage == .simplifiedChinese
        else {
            return Outcome(note: "NLEmbedding skipped (language outside en/zh-Hans); concept route only", boosts: [:])
        }
        guard let embedding = NLEmbedding.sentenceEmbedding(for: queryLanguage) else {
            return Outcome(
                note: "NLEmbedding sentence model unavailable for \(queryLanguage.rawValue); concept route only",
                boosts: [:]
            )
        }
        var boosts: [String: Int] = [:]
        var evaluated = 0
        var boosted = 0
        for doc in docs {
            let text = [doc.title, doc.taskText ?? "", doc.rawText]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: ". ")
            guard text.count >= 3 else { continue }
            guard let docLanguage = NLLanguageRecognizer.dominantLanguage(for: text),
                  docLanguage == queryLanguage
            else { continue }
            evaluated += 1
            let distance = Double(embedding.distance(between: query, and: text))
            guard distance.isFinite, distance >= 0 else { continue }
            if distance < 0.55 {
                let boost = Int(((0.55 - distance) / 0.55 * 22.0).rounded())
                if boost > 0 {
                    boosts[doc.key] = boost
                    boosted += 1
                }
            }
        }
        let note: String
        if evaluated == 0 {
            note = "NLEmbedding \(queryLanguage.rawValue) ready; no same-language candidates to compare"
        } else {
            note = "NLEmbedding \(queryLanguage.rawValue) sentence distance compared \(evaluated) same-language candidate\(evaluated == 1 ? "" : "s"), boosted \(boosted)"
        }
        return Outcome(note: note, boosts: boosts)
        #else
        return Outcome(note: "NLEmbedding unavailable in this build; concept route only", boosts: [:])
        #endif
    }
}

// MARK: - Ask retrieval extension

/// Words/phrases that trigger the tasks, notes or memories tool. They are
/// removed from the query before term analysis so a listing request does not
/// require the word "task"/"note"/"memory" to appear in the stored passage.
fileprivate func askStripIntentWords(_ text: String, intent: AskIntent) -> String {
    let phrases: [String]
    switch intent {
    case .tasks:
        phrases = [
            "what do i still owe her", "what do i still owe him", "what do i still owe them",
            "what do we still owe her", "what do we still owe him", "what do we still owe them",
            "what do i owe her", "what do i owe him", "what do i owe them",
            "what do we owe her", "what do we owe him", "what do we owe them",
            "what else do i owe", "what do i still owe", "what do we still owe",
            "what do i owe", "what do we owe",
            "我欠她什么", "我欠他什么", "我欠他们什么", "我欠什么", "我欠她", "我欠他",
            "我欠他们", "我欠",
            "what are my open tasks", "what are my tasks", "what are my action items",
            "what do i need to do", "what do i have to do", "what am i supposed to do",
            "what's on my plate", "whats on my plate", "what did i commit",
            "show my open tasks", "show my tasks", "list my open tasks",
            "list my tasks", "show tasks", "list tasks", "task list",
            "open tasks", "open task", "action items", "action item",
            "my tasks", "my task", "my action items", "pending tasks",
            "outstanding tasks", "unfinished tasks", "follow-ups", "follow ups",
            "my commitments", "to-dos", "to-do", "todos", "todo list", "my todo",
            "tasks", "task", "todo", "待办事项", "未完成的任务", "我的行动项",
            "跟进事项", "我的任务", "有哪些任务", "还有什么任务", "要做的事",
            "我需要做什么", "待办", "任务", "行动项", "跟进", "tugasan saya",
            "senarai tugas", "open", "pending", "outstanding", "unfinished",
            "show", "list", "for"
        ]
    case .notes:
        phrases = [
            "what do my notes say about", "what do my notes say",
            "what does my note say about", "what does my note say",
            "what did the notes say about", "what did the notes say",
            "what did the note say about", "what did the note say",
            "what do the notes say about", "what do the notes say",
            "what do my notes say", "my notes", "my note", "the notes",
            "the note", "notes about", "note about", "notes say", "notes said",
            "note say", "note says", "note said", "show notes", "in my note",
            "from my note", "notes", "note", "say", "said", "show", "tell me",
            "what do", "what does", "what did", "about", "笔记里", "笔记说",
            "笔记提到", "我的笔记", "笔记", "备忘", "关于", "说了什么", "说什么"
        ]
    case .memories:
        phrases = [
            "what do you remember about me", "what have you remembered",
            "what do you know about me", "memories about me", "saved memories",
            "reviewable memories", "memory facts", "facts about me",
            "my preferences", "my preference", "my memories", "my memory",
            "about me", "remember", "memories", "memory", "facts", "preferences",
            "关于我", "我的记忆", "我的偏好", "你记得我", "记住的", "记住",
            "记忆", "偏好"
        ]
    case .greeting, .recall:
        // Recall keeps the original text so exact acronyms/codes ("API",
        // "MGL-001") are still recognized as exact terms.
        return text
    }
    var working = askFold(text)
    for phrase in phrases.sorted(by: { $0.count > $1.count }) {
        let folded = askFold(phrase)
        guard !folded.isEmpty else { continue }
        working = askRemovingPhrase(working, folded)
    }
    return working.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

extension MemorySearch {
    /// Builds the shared immutable Ask index (transcript segments, notes,
    /// reviewable facts and action items with tokens, stems, concepts, people
    /// evidence and occurrence dates) once for a library revision. The UI
    /// caches the returned opaque value keyed by the store's
    /// `searchLibraryRevision` and hands it back to `askRetrieval` so scope,
    /// question, filter, date and model changes do not rescan the library.
    static func prepareAskIndex(
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        vocabulary: [VocabularyEntry] = [],
        facts: [MemoryFact] = []
    ) -> PreparedAskIndex {
        PreparedAskIndex(index: askBuildIndex(
            meetings: meetings,
            notes: notes,
            vocabulary: vocabulary,
            facts: facts
        ))
    }

    /// On-device natural-language Ask retrieval. Same inputs (question,
    /// library, vocabulary, filters, scope, prior context, prepared index,
    /// now and calendar) always produce the same interpretation, evidence and
    /// results. Passing a `preparedIndex` built from the same library skips
    /// the per-question index build; omitting it builds the index once for
    /// this call.
    static func askRetrieval(
        question: String,
        meetings: [MeetingRecord],
        notes: [NoteRecord],
        vocabulary: [VocabularyEntry] = [],
        filters: SearchFilters = .none,
        scope: ChatScope? = nil,
        priorContext: String? = nil,
        facts: [MemoryFact] = [],
        interpretDateInQuestion: Bool = true,
        preparedIndex: PreparedAskIndex? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> AskRetrievalOutcome {
        let trimmedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuestion.isEmpty else { return AskRetrievalOutcome.empty(question: question) }

        let intent = askIntent(for: trimmedQuestion)
        if intent == .greeting {
            let folded = askFold(trimmedQuestion)
            let reply: String
            if folded.contains("thank") || folded.contains("谢谢") || folded.contains("terima kasih") {
                reply = "You're welcome."
            } else {
                reply = "Hi — ask me what was decided, who owns what, or what your notes say. I only answer from your saved records and show the source."
            }
            let coverage = AskMeaningCoverage(
                routeName: "On-device concept lexicon",
                languages: AskMeaningLexicon.languages,
                conceptCount: AskMeaningLexicon.entries.count,
                matchedConcepts: [],
                usedFallback: false,
                matchedAcrossMeaning: false,
                semanticRerank: "NLEmbedding not used"
            )
            let interpretation = AskInterpretation(
                question: trimmedQuestion,
                effectiveQuery: trimmedQuestion,
                intent: .greeting,
                dateRange: nil,
                datePhrase: nil,
                dateInheritedFromFollowUp: false,
                people: [],
                peopleInheritedFromFollowUp: false,
                projectAliases: [],
                followUpUsed: false,
                inheritedAnchors: [],
                exactPhrases: [],
                scopeLabel: askScopeLabel(scope, meetings: meetings),
                meaning: coverage
            )
            return AskRetrievalOutcome(
                interpretation: interpretation,
                evidence: [],
                results: [],
                directReply: reply
            )
        }

        let index = preparedIndex?.index ?? askBuildIndex(
            meetings: meetings,
            notes: notes,
            vocabulary: vocabulary,
            facts: facts
        )
        let explicitPeople = filters.searchablePeople
        let prior = askPriorTurn(from: priorContext)
        let followUp = prior != nil && askIsFollowUpQuestion(trimmedQuestion)

        // Date words: explicit/interpreted filter first, then the question's
        // own words, then a follow-up's inherited date phrase.
        let resolution = SearchDateResolver.resolve(query: trimmedQuestion, now: now, calendar: calendar)
        let dateStripped = resolution.didFindExpression ? resolution.remainingQuery : trimmedQuestion
        let strippedQuestion = askStripIntentWords(dateStripped, intent: intent)
        var dateRange: SearchDateRange? = filters.dateRange
        var datePhrase: String? = filters.dateRange?.expression.matchedText
        var dateInherited = false
        if dateRange == nil, resolution.didFindExpression, interpretDateInQuestion {
            dateRange = resolution.range
            datePhrase = resolution.expression?.matchedText
        }

        // Prior turn analysis for follow-up inheritance.
        var priorAnalysis: AskAnalysis?
        var priorQuestionStripped: String?
        if followUp, let priorQuestion = prior?.question, !priorQuestion.isEmpty {
            let priorResolution = SearchDateResolver.resolve(query: priorQuestion, now: now, calendar: calendar)
            let priorStripped = priorResolution.didFindExpression
                ? priorResolution.remainingQuery
                : priorQuestion
            priorQuestionStripped = priorStripped
            priorAnalysis = askAnalyze(question: priorStripped, contentQuery: priorStripped, index: index)
            if dateRange == nil, priorResolution.didFindExpression, interpretDateInQuestion {
                dateRange = priorResolution.range
                datePhrase = priorResolution.expression?.matchedText
                dateInherited = true
            }
        }

        var analysis = askAnalyze(question: strippedQuestion, contentQuery: dateStripped, index: index)
        var effectiveQuestion = strippedQuestion
        var inheritedAnchors: [String] = []
        var followUpUsed = false

        // People: explicit filter wins; otherwise names in the question;
        // otherwise a follow-up inherits the prior turn's people.
        var people: [String] = []
        var peopleInherited = false
        if !explicitPeople.isEmpty {
            people = explicitPeople
        } else if !analysis.detectedPeople.isEmpty {
            people = analysis.detectedPeople
        } else if followUp, let priorStripped = priorQuestionStripped {
            let priorPeople = askDetectPeople(in: askFold(priorStripped), index: index)
            if !priorPeople.isEmpty {
                people = priorPeople
                peopleInherited = true
                inheritedAnchors.append(contentsOf: priorPeople)
            }
        }

        if followUp, let priorAnalysis {
            followUpUsed = true
            // Topic anchors are inherited only when the follow-up has no
            // topic-bearing content of its own ("why?", "后来呢", "what about it?").
            let ownTopics = analysis.topicConcepts.subtracting(["change"])
            let hasOwnTopic = !analysis.unknownTerms.isEmpty || !ownTopics.isEmpty
            var inheritedTopic = false
            if !hasOwnTopic {
                var anchors: [String] = []
                for term in priorAnalysis.terms where !term.isCJK {
                    guard !askStopwords.contains(term.value),
                          !askGenericQuestionTokens.contains(term.value),
                          !askFollowUpPronouns.contains(term.value),
                          !anchors.contains(term.value),
                          term.value.count >= 2 || term.value.contains(where: \.isNumber)
                    else { continue }
                    anchors.append(term.value)
                }
                for term in priorAnalysis.terms where term.isCJK {
                    guard !term.concepts.isEmpty, !anchors.contains(term.value) else { continue }
                    guard !askCJKStopwords.contains(term.value) else { continue }
                    anchors.append(term.value)
                }
                for chunk in priorAnalysis.unknownTerms where chunk.isCJK && !anchors.contains(chunk.value) {
                    anchors.append(chunk.value)
                }
                if !anchors.isEmpty {
                    inheritedAnchors.append(contentsOf: anchors)
                    effectiveQuestion = (effectiveQuestion + " " + anchors.joined(separator: " ")).trimmingCharacters(in: .whitespacesAndNewlines)
                    inheritedTopic = true
                }
            }
            // Project/product aliases carry into a follow-up that does not
            // name its own alias ("and the deadline?" after a Product X turn).
            if analysis.projectAliases.isEmpty, !priorAnalysis.vocabMatchSpellings.isEmpty {
                let spellings = priorAnalysis.vocabMatchSpellings
                inheritedAnchors.append(contentsOf: spellings)
                effectiveQuestion = (effectiveQuestion + " " + spellings.joined(separator: " ")).trimmingCharacters(in: .whitespacesAndNewlines)
                inheritedTopic = true
            }
            if inheritedTopic {
                analysis = askAnalyze(question: effectiveQuestion, contentQuery: effectiveQuestion, index: index)
            }
        }

        let expandedPeople = people.isEmpty
            ? []
            : SearchPeopleMatcher.expandedNames(people, vocabulary: vocabulary).map(askFold)
        let planScopeLabel = askScopeLabel(scope, meetings: meetings)
        let listingMode = intent != .recall && !analysis.hasContentWords
        // "What do I owe her?" with no resolved person must not guess who
        // "her" is and must not fall back to listing every open task.
        let owePronounUnresolved = intent == .tasks
            && askOweObjectIsPronoun(askFold(trimmedQuestion))
            && people.isEmpty
        let asksForCompleted = {
            let folded = askFold(trimmedQuestion)
            return folded.contains("done") || folded.contains("completed")
                || folded.contains("finished") || folded.contains("closed")
                || folded.contains("完成") || folded.contains("已做")
        }()

        // Scope constraint: meeting, day, topic or whole library.
        var topicConstraint: AskAnalysis?
        var topicMeetingIDs = Set<UUID>()
        if let scope, scope.kind == .topic {
            let topicText = (scope.topic ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !topicText.isEmpty {
                let topicAnalysis = askAnalyze(question: topicText, contentQuery: topicText, index: index)
                topicConstraint = topicAnalysis
                for doc in index.docs where doc.kind == .transcript && doc.meetingID != nil {
                    if askDocMatchesTopic(doc, topic: topicAnalysis), let id = doc.meetingID {
                        topicMeetingIDs.insert(id)
                    }
                }
            }
        }

        func scopeAllows(_ doc: AskIndexedDoc) -> Bool {
            guard let scope else { return true }
            switch scope.kind {
            case .library:
                return true
            case .meeting:
                guard let id = scope.meetingID else { return true }
                return doc.linkedMeetingIDs.contains(id)
            case .day:
                guard let dayKey = scope.dayKey, let occurred = doc.occurredAt else { return false }
                return SearchDateRange.dayKey(for: occurred, calendar: calendar) == dayKey
            case .topic:
                guard let topicConstraint else { return true }
                if askDocMatchesTopic(doc, topic: topicConstraint) { return true }
                return !doc.linkedMeetingIDs.isDisjoint(with: topicMeetingIDs)
            }
        }

        let sourceAllows: (SearchHitKind) -> Bool = { kind in
            if owePronounUnresolved { return false }
            switch intent {
            case .tasks: return kind == .task && filters.sources.includesMeetings
            case .notes: return kind == .note && filters.sources.includesNotes
            case .memories: return kind == .fact && filters.sources == .all
            case .greeting: return false
            case .recall:
                switch kind {
                case .transcript, .task: return filters.sources.includesMeetings
                case .note: return filters.sources.includesNotes
                case .fact: return filters.sources == .all
                }
            }
        }

        let queryPhrase = analysis.foldedQuery
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        var candidates: [AskCandidate] = []
        for doc in index.docs {
            if Task.isCancelled { return AskRetrievalOutcome.empty(question: question) }
            guard sourceAllows(doc.kind) else { continue }
            guard scopeAllows(doc) else { continue }
            if let dateRange {
                guard let occurred = doc.occurredAt, dateRange.contains(occurred) else { continue }
            }
            if !expandedPeople.isEmpty {
                guard expandedPeople.contains(where: { SearchPeopleMatcher.matches(doc.peopleText, $0) }) else {
                    continue
                }
            }
            if intent == .tasks, doc.taskInfo?.completed == true, !asksForCompleted { continue }
            if listingMode {
                let base = doc.kind == .task ? 30 : 20
                candidates.append(AskCandidate(
                    doc: doc,
                    score: base,
                    lexicalTermMatches: 0,
                    directMatches: 0,
                    meaningOnly: false
                ))
                continue
            }
            // Exact terms (quoted phrases, codes, acronyms) must appear in the
            // stored words themselves (not vocabulary-expanded text).
            if !analysis.hardTerms.isEmpty {
                let allPresent = analysis.hardTerms.allSatisfy { term in
                    askContainsPhrase(doc.literalText, term)
                }
                guard allPresent else { continue }
            }

            var lexicalScore = 0
            var lexicalTermMatches = 0
            var unknownsSatisfied = true

            // Vocabulary phrase bonus (alias ↔ canonical phrase, e.g. the
            // question's "Product X" matching stored "Apollo").
            if analysis.vocabPhrases.contains(where: { askContainsPhrase(doc.analysisText, $0) }) {
                lexicalScore += 24
            }
            if queryPhrase.count >= 3, askContainsPhrase(doc.literalText, queryPhrase) {
                lexicalScore += 28
            }
            lexicalScore += 18 * analysis.hardTerms.count

            for term in analysis.terms {
                if term.isCJK {
                    let contains = doc.analysisText.contains(term.value)
                    if contains {
                        lexicalTermMatches += 1
                        lexicalScore += term.isUnknown ? 12 : 8
                    } else if term.isUnknown {
                        unknownsSatisfied = false
                    }
                } else {
                    let direct = askTokenInSet(term.value, tokens: doc.tokens, stems: doc.stems)
                    let viaVariant = !direct && term.variants.contains(where: {
                        askTokenInSet($0, tokens: doc.tokens, stems: doc.stems)
                    })
                    if direct {
                        lexicalTermMatches += 1
                        lexicalScore += 10
                    } else if viaVariant {
                        lexicalTermMatches += 1
                        lexicalScore += 7
                    } else if term.isUnknown {
                        unknownsSatisfied = false
                    }
                }
            }
            if !analysis.terms.isEmpty, lexicalTermMatches == analysis.terms.count {
                lexicalScore += 10
            } else if !analysis.terms.isEmpty, lexicalTermMatches * 2 >= analysis.terms.count {
                lexicalScore += 4
            }
            if !queryPhrase.isEmpty, doc.titleFolded.contains(queryPhrase) {
                lexicalScore += 16
            }
            if !queryPhrase.isEmpty, doc.titleFolded == queryPhrase {
                lexicalScore += 24
            }

            let directMatches = analysis.directConcepts.filter { doc.directConcepts.contains($0) }.count
            let topicMatch = analysis.topicConcepts.isEmpty
                || analysis.topicConcepts.isSubset(of: doc.directConcepts)
            guard unknownsSatisfied, topicMatch else { continue }
            guard directMatches > 0 || lexicalTermMatches > 0 || lexicalScore > 0 else { continue }
            // At least one real anchor: a direct concept match, a hard exact
            // term, a vocabulary phrase, or a content term match.
            if directMatches == 0, lexicalTermMatches == 0, analysis.vocabPhrases.isEmpty, analysis.hardTerms.isEmpty {
                continue
            }

            var conceptScore = directMatches * 14
            if directMatches > 0 {
                let relatedOverlap = analysis.relatedWeights.keys.filter {
                    !analysis.directConcepts.contains($0) && doc.concepts[$0] != nil
                }.count
                conceptScore += min(relatedOverlap, 4) * 4
                if analysis.directConcepts.isSubset(of: doc.directConcepts) {
                    conceptScore += 8
                }
            }
            let total = lexicalScore + conceptScore
            guard total > 0 else { continue }
            let meaningOnly = directMatches > 0 && lexicalTermMatches == 0
            candidates.append(AskCandidate(
                doc: doc,
                score: total,
                lexicalTermMatches: lexicalTermMatches,
                directMatches: directMatches,
                meaningOnly: meaningOnly
            ))
        }

        func sortCandidates() {
            candidates.sort { left, right in
                if left.score != right.score { return left.score > right.score }
                if left.doc.order != right.doc.order { return left.doc.order < right.doc.order }
                if left.doc.lineIndex != right.doc.lineIndex { return left.doc.lineIndex < right.doc.lineIndex }
                return left.doc.key < right.doc.key
            }
        }
        sortCandidates()

        // Optional same-language semantic rerank via Apple NLEmbedding on the
        // bounded top candidates. It only adjusts scores; eligibility, exact
        // terms, date/people/scope constraints and evidence rules are unchanged.
        var semanticNote = "NLEmbedding not used"
        if !listingMode, !candidates.isEmpty {
            let semantic = AskLocalSentenceRoute.rerank(
                query: trimmedQuestion,
                docs: candidates.prefix(16).map(\.doc)
            )
            semanticNote = semantic.note
            if !semantic.boosts.isEmpty {
                candidates = candidates.map { candidate in
                    guard let boost = semantic.boosts[candidate.doc.key] else { return candidate }
                    return AskCandidate(
                        doc: candidate.doc,
                        score: candidate.score + boost,
                        lexicalTermMatches: candidate.lexicalTermMatches,
                        directMatches: candidate.directMatches,
                        meaningOnly: candidate.meaningOnly
                    )
                }
                sortCandidates()
            }
        }

        // Evidence-eligible candidates: stale derived entries (memories and
        // action items whose quoted source no longer matches) never become
        // answer evidence; they remain ordinary results with their stale flag.
        let evidenceEligible = candidates.filter { candidate in
            switch candidate.doc.kind {
            case .transcript, .note: return true
            case .fact: return candidate.doc.factInfo?.provenanceIsCurrent ?? false
            case .task: return candidate.doc.taskInfo?.provenanceIsCurrent ?? false
            }
        }

        let limit = Self.evidenceLimit
        var selected: [AskIndexedDoc] = []
        var selectedKeys = Set<String>()
        func appendSelected(_ doc: AskIndexedDoc) {
            guard selected.count < limit, selectedKeys.insert(doc.key).inserted else { return }
            selected.append(doc)
        }

        let reserveForContext = evidenceEligible.count > limit ? min(2, max(1, limit / 4)) : 0
        let rankedSlots = evidenceEligible.count > limit ? max(1, limit - reserveForContext) : evidenceEligible.count
        for candidate in evidenceEligible.prefix(rankedSlots) {
            appendSelected(candidate.doc)
        }

        if selected.count < limit {
            // Nearby evidence: an adjacent line in the same meeting that
            // shares a subject with the hit or the question, or a later
            // reversal/change line in the same meeting that shares the
            // subject (or directly conflicts with a selected line). The pool
            // is every in-scope transcript line of the meeting, not only
            // lines that matched the query words, so "keep X … actually,
            // remove it" stays together even when the reversal never repeats
            // the query terms.
            let selectedSnapshot = selected
            var contextCandidates: [(doc: AskIndexedDoc, priority: Int)] = []
            for context in index.docs where !selectedKeys.contains(context.key) {
                guard context.kind == .transcript, context.meetingID != nil else { continue }
                guard sourceAllows(.transcript), scopeAllows(context) else { continue }
                if let dateRange {
                    guard let occurred = context.occurredAt, dateRange.contains(occurred) else { continue }
                }
                if !expandedPeople.isEmpty {
                    guard expandedPeople.contains(where: { SearchPeopleMatcher.matches(context.peopleText, $0) }) else {
                        continue
                    }
                }
                // Quoted phrases, codes and acronyms are hard constraints for
                // nearby evidence too: a context line that lacks an exact term
                // the question required is never pulled in just for being near.
                if !analysis.hardTerms.isEmpty {
                    let exactPresent = analysis.hardTerms.allSatisfy { term in
                        askContainsPhrase(context.literalText, term)
                    }
                    guard exactPresent else { continue }
                }
                var priority = 0
                for hit in selectedSnapshot where hit.kind == .transcript && hit.meetingID == context.meetingID {
                    let sameLocale = hit.locale == context.locale
                    let distance = abs(hit.lineIndex - context.lineIndex)
                    let adjacent = sameLocale && distance >= 1 && distance <= 2
                    let sharesHitSubject = askDocsShareSubject(hit, context)
                    let sharesQuerySubject = askDocMatchesQuerySubject(context, analysis: analysis)
                    let conflict = Self.askConflictReason(between: hit.rawText, and: context.rawText) != nil
                    if conflict {
                        priority = max(priority, 3)
                    } else if context.hasChangeMarker && (sharesHitSubject || sharesQuerySubject) {
                        priority = max(priority, 2)
                    } else if adjacent && (sharesHitSubject || sharesQuerySubject) {
                        priority = max(priority, 1)
                    } else if context.hasChangeMarker && adjacent {
                        priority = max(priority, 2)
                    }
                }
                if priority > 0 { contextCandidates.append((context, priority)) }
            }
            contextCandidates.sort { left, right in
                if left.priority != right.priority { return left.priority > right.priority }
                if left.doc.order != right.doc.order { return left.doc.order < right.doc.order }
                return left.doc.key < right.doc.key
            }
            for item in contextCandidates {
                guard selected.count < limit else { break }
                appendSelected(item.doc)
            }
            if selected.count < limit {
                for candidate in evidenceEligible where !selectedKeys.contains(candidate.doc.key) {
                    guard selected.count < limit else { break }
                    appendSelected(candidate.doc)
                }
            }
        }

        // Stable numbering: chronological by occurrence, then deterministic
        // meeting/key/line order; same evidence set → same numbers.
        selected.sort { left, right in
            if let a = left.occurredAt, let b = right.occurredAt, a != b { return a < b }
            if left.occurredAt != nil, right.occurredAt == nil { return true }
            if left.occurredAt == nil, right.occurredAt != nil { return false }
            if left.meetingID != right.meetingID {
                return (left.meetingID?.uuidString ?? "") < (right.meetingID?.uuidString ?? "")
            }
            if left.lineIndex != right.lineIndex { return left.lineIndex < right.lineIndex }
            if left.locale != right.locale { return (left.locale ?? "") < (right.locale ?? "") }
            return left.key < right.key
        }

        let evidence: [AskEvidence] = selected.enumerated().map { offset, doc in
            AskEvidence(
                number: offset + 1,
                hit: makeAskHit(doc, analysis: analysis),
                sourceText: doc.rawText,
                occurredAt: doc.occurredAt
            )
        }
        let results = candidates.prefix(24).map { makeAskHit($0.doc, analysis: analysis) }
        let usedFallback = analysis.topicConcepts.isEmpty && !analysis.unknownTerms.isEmpty
        let meaningMatched = candidates.prefix(limit).contains(where: \.meaningOnly)
        let coverage = AskMeaningCoverage(
            routeName: "On-device concept lexicon",
            languages: AskMeaningLexicon.languages,
            conceptCount: AskMeaningLexicon.entries.count,
            matchedConcepts: analysis.conceptLabels,
            usedFallback: usedFallback,
            matchedAcrossMeaning: meaningMatched,
            semanticRerank: semanticNote
        )
        let interpretation = AskInterpretation(
            question: trimmedQuestion,
            effectiveQuery: effectiveQuestion,
            intent: intent,
            dateRange: dateRange,
            datePhrase: datePhrase,
            dateInheritedFromFollowUp: dateInherited,
            people: people,
            peopleInheritedFromFollowUp: peopleInherited,
            projectAliases: analysis.projectAliases,
            followUpUsed: followUpUsed,
            inheritedAnchors: inheritedAnchors,
            exactPhrases: analysis.exactPhrases,
            scopeLabel: planScopeLabel,
            meaning: coverage
        )
        return AskRetrievalOutcome(
            interpretation: interpretation,
            evidence: evidence,
            results: results,
            directReply: nil
        )
    }

    /// Deterministic, extractive grounded answer used when Qwen3 weights are
    /// not installed/unavailable (or as the no-model fallback). Each claim is
    /// a verbatim sentence from one evidence item with its citation marker;
    /// the composed ANSWER/CITATIONS text then goes through the same
    /// `parseAnswer` validation as a model reply, so an extractive answer can
    /// never skip claim checks, conflicts or abstention.
    static func extractiveAnswer(question: String, evidence: [AskEvidence]) -> ParsedAnswer {
        guard !evidence.isEmpty else {
            return ParsedAnswer(
                text: "Insufficient evidence",
                citations: [],
                abstained: true,
                abstentionReason: .noEvidence
            )
        }
        let analysis = askAnalyze(
            question: question,
            contentQuery: question,
            index: AskSearchIndex(docs: [], vocabulary: [], knownPeople: [], vocabularyEquivalents: [:])
        )
        let queryConcepts = analysis.directConcepts
        struct Pick {
            let number: Int
            let text: String
        }
        var picks: [Pick] = []
        var usedNumbers = Set<Int>()
        var wordBudget = 0

        for item in evidence {
            if Task.isCancelled { break }
            let sentences = askSentences(item.sourceText)
            guard !sentences.isEmpty else { continue }
            var best: (text: String, score: Int)?
            for sentence in sentences {
                let folded = askFold(sentence)
                let tokens = askTokens(in: folded)
                let tokenSet = Set(tokens.latin)
                let stems = Set(tokens.latin.map(askStem))
                var score = 0
                for term in analysis.terms {
                    if term.isCJK {
                        if folded.contains(term.value) { score += 6 }
                    } else if askTokenInSet(term.value, tokens: tokenSet, stems: stems) {
                        score += 6
                    } else if term.variants.contains(where: { askTokenInSet($0, tokens: tokenSet, stems: stems) }) {
                        score += 4
                    }
                }
                if !queryConcepts.isEmpty {
                    let sentenceConcepts = AskMeaningLexicon.concepts(inFolded: folded).direct
                    score += sentenceConcepts.intersection(queryConcepts).count * 4
                }
                if score > (best?.score ?? 0) { best = (sentence, score) }
            }
            let fallback: (text: String, score: Int)? = sentences.first.map { (text: $0, score: 0) }
            guard let chosen = best ?? fallback else { continue }
            let answerText: String
            if let state = item.hit.task?.downstreamState {
                answerText = "\(chosen.text) — \(state)"
            } else {
                answerText = chosen.text
            }
            let words = answerText.split(whereSeparator: \.isWhitespace).count
            // Bound the composed answer to roughly 80 words / 3 citations.
            if picks.count >= 3 { break }
            if picks.count >= 1, wordBudget + words > 75 { continue }
            if picks.count == 0, words > 80 { continue }
            if usedNumbers.insert(item.number).inserted {
                picks.append(Pick(number: item.number, text: answerText))
                wordBudget += words
            }
        }
        guard !picks.isEmpty else {
            return ParsedAnswer(
                text: "Insufficient evidence",
                citations: [],
                abstained: true,
                abstentionReason: .modelDeclined
            )
        }
        let inline = picks.map { "\($0.text) [\($0.number)]" }.joined(separator: " ")
        let citationLine = picks.map { String($0.number) }.joined(separator: ", ")
        let raw = "ANSWER: \(inline)\nCITATIONS: \(citationLine)"
        if let parsed = parseAnswer(raw, evidence: evidence) { return parsed }
        return ParsedAnswer(
            text: "Insufficient evidence",
            citations: [],
            abstained: true,
            abstentionReason: .unsupportedClaim
        )
    }

    // MARK: Ask intent and routing helpers

    static func askIntent(for question: String) -> AskIntent {
        let folded = askFold(question).trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = folded.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let stripped = compact.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))

        let greetingExact: Set<String> = [
            "hi", "hello", "hey", "hi there", "hello there", "hey there",
            "good morning", "good afternoon", "good evening", "how are you",
            "who are you", "what can you do", "help", "thanks", "thank you",
            "hi hootz", "hello hootz", "hey hootz", "你好", "您好", "嗨", "哈喽",
            "早上好", "下午好", "晚上好", "谢谢", "多谢", "在吗"
        ]
        if greetingExact.contains(stripped) { return .greeting }
        let greetingPrefixes = [
            "hi ", "hello ", "hey ", "good morning", "good afternoon",
            "good evening", "你好", "您好", "嗨", "哈喽"
        ]
        if greetingPrefixes.contains(where: { compact.hasPrefix($0) }), compact.count <= 24 {
            let remainder = compact
            let questionMarkers = [
                "what", "when", "where", "who", "why", "how", "did", "do", "does",
                "什么", "谁", "哪", "为什么", "怎么", "吗", "多少"
            ]
            if !questionMarkers.contains(where: { remainder.contains($0) }) {
                return .greeting
            }
        }

        if askOweObligationQuestion(stripped) { return .tasks }

        let taskPatterns = [
            "my tasks", "my task", "open tasks", "open task", "action items",
            "action item", "to-do", "to-dos", "todos", "todo list", "my todo",
            "what do i need to do", "what do i have to do",
            "what am i supposed to do", "what's on my plate",
            "whats on my plate", "my commitments", "what did i commit",
            "outstanding tasks", "pending tasks", "unfinished tasks",
            "follow-ups", "follow ups", "list tasks", "show tasks", "list my tasks",
            "show my tasks", "task list", "待办", "我的任务", "有哪些任务",
            "还有什么任务", "未完成的任务", "要做的事", "我需要做什么", "我的行动项",
            "跟进事项", "tugasan saya", "senarai tugas"
        ]
        if stripped == "tasks" || stripped == "todo" || stripped == "task" || stripped == "待办" {
            return .tasks
        }
        if taskPatterns.contains(where: { compact.contains($0) }) { return .tasks }

        let notePatterns = [
            "my notes", "my note", "the notes", "the note", "notes say",
            "notes said", "note say", "note says", "note said", "in my note",
            "from my note", "show notes", "what do my notes", "what does my note",
            "notes about", "note about", "笔记", "备忘", "笔记里", "笔记说",
            "笔记提到", "我的笔记"
        ]
        if notePatterns.contains(where: { compact.contains($0) }) { return .notes }
        if compact.contains(" note ") || compact.contains(" notes ") || compact.hasPrefix("note ") || compact.hasPrefix("notes ") {
            if ["say", "says", "said", "write", "wrote", "mention", "mentions", "about"].contains(where: { compact.contains($0) }) {
                return .notes
            }
        }

        let memoryPatterns = [
            "about me", "my preferences", "my preference", "my memory",
            "my memories", "memories about", "saved memories",
            "reviewable memories", "memory facts", "facts about me",
            "what have you remembered", "what do you remember about me",
            "记住", "记忆", "偏好", "关于我"
        ]
        if memoryPatterns.contains(where: { compact.contains($0) }) { return .memories }
        return .recall
    }

    static func askScopeLabel(_ scope: ChatScope?, meetings: [MeetingRecord]) -> String? {
        guard let scope else { return nil }
        switch scope.kind {
        case .library: return "Whole library"
        case .day: return scope.dayKey.map { "Day \($0)" } ?? "Day chat"
        case .meeting:
            if let id = scope.meetingID, let meeting = meetings.first(where: { $0.id == id }) {
                return "Meeting: \(meeting.title)"
            }
            return "Meeting chat"
        case .topic:
            let topic = scope.topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return topic.isEmpty ? "Topic chat" : "Topic: \(topic)"
        }
    }

    static func askFactInfo(for fact: MemoryFact, meetings: [MeetingRecord], notes: [NoteRecord]) -> FactHitInfo {
        factHitInfo(for: fact, meetings: meetings, notes: notes)
    }

    static func askFactOccurrence(_ fact: MemoryFact, meetings: [MeetingRecord], notes: [NoteRecord]) -> Date? {
        factOccurrence(fact, meetings: meetings, notes: notes)
    }

    static func askHasChangeMarker(_ text: String) -> Bool {
        hasChangeMarker(text)
    }

    static func askConflictReason(between first: String, and second: String) -> String? {
        conflictReason(between: first, and: second)
    }

    static func askTaskDisplayText(_ item: ProposedActionItem) -> String {
        let base = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return "" }
        var parts: [String] = [base]
        if let owner = askTrimmedOrNil(item.owner) { parts.append("Owner: \(owner)") }
        if let due = askTrimmedOrNil(item.due) { parts.append("Due: \(due)") }
        if item.isCompleted { parts.append("Done") }
        return parts.joined(separator: " · ")
    }
}

fileprivate func askDocMatchesTopic(_ doc: AskIndexedDoc, topic: AskAnalysis) -> Bool {
    guard !topic.terms.isEmpty || !topic.hardTerms.isEmpty else { return true }
    for term in topic.hardTerms where !askContainsPhrase(doc.literalText, term) {
        return false
    }
    for term in topic.unknownTerms {
        if term.isCJK {
            if !doc.analysisText.contains(term.value) { return false }
        } else {
            let ok = askTokenInSet(term.value, tokens: doc.tokens, stems: doc.stems)
                || term.variants.contains(where: { askTokenInSet($0, tokens: doc.tokens, stems: doc.stems) })
            if !ok { return false }
        }
    }
    if !topic.topicConcepts.isEmpty, !topic.topicConcepts.isSubset(of: doc.directConcepts) {
        return false
    }
    return true
}

/// Whether two passages share a real subject in their own body text:
/// a concept, a meaningful Latin/CJK token, or a stem. Record titles are
/// deliberately excluded (see `AskIndexedDoc.body*`), otherwise every line of
/// one meeting would "share" the title and adjacent unrelated lines would be
/// pulled into evidence.
fileprivate func askDocsShareSubject(_ first: AskIndexedDoc, _ second: AskIndexedDoc) -> Bool {
    if !first.bodyConcepts.isDisjoint(with: second.bodyConcepts) { return true }
    let sharedTokens = first.bodyTokens.intersection(second.bodyTokens).filter { token in
        (token.count >= 3 || askHasCJK(token)) && !askStopwords.contains(token)
    }
    if !sharedTokens.isEmpty { return true }
    let sharedStems = first.bodyStems.intersection(second.bodyStems).filter { stem in
        stem.count >= 3 && !askStopwords.contains(stem)
    }
    return !sharedStems.isEmpty
}

/// Whether a nearby context candidate is about the question's own subject
/// (body only). A meeting-title word shared by every line is not enough.
fileprivate func askDocMatchesQuerySubject(_ doc: AskIndexedDoc, analysis: AskAnalysis) -> Bool {
    if !analysis.directConcepts.isDisjoint(with: doc.bodyConcepts) { return true }
    for term in analysis.terms {
        if term.isCJK {
            if doc.bodyText.contains(term.value) { return true }
        } else if askTokenInSet(term.value, tokens: doc.bodyTokens, stems: doc.bodyStems) {
            return true
        } else if term.variants.contains(where: { askTokenInSet($0, tokens: doc.bodyTokens, stems: doc.bodyStems) }) {
            return true
        }
    }
    return false
}

fileprivate func askExcerpt(from text: String, analysis: AskAnalysis) -> String {
    guard !text.isEmpty else { return "" }
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    var matchRange: Range<String.Index>?
    var candidates: [String] = []
    candidates.append(contentsOf: analysis.exactPhrases)
    candidates.append(contentsOf: analysis.vocabPhrases)
    for term in analysis.terms {
        candidates.append(term.value)
        candidates.append(contentsOf: term.variants)
    }
    for candidate in candidates where !candidate.isEmpty {
        if let range = text.range(of: candidate, options: options) {
            matchRange = range
            break
        }
    }
    let match = matchRange ?? (text.startIndex..<text.startIndex)
    let start = text.index(match.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
    let contextEnd = text.index(match.upperBound, offsetBy: 80, limitedBy: text.endIndex) ?? text.endIndex
    let end = text.index(start, offsetBy: 140, limitedBy: contextEnd) ?? contextEnd
    let snippet = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let prefix = start == text.startIndex ? "" : "…"
    let suffix = end == text.endIndex ? "" : "…"
    return prefix + snippet + suffix
}

fileprivate func makeAskHit(_ doc: AskIndexedDoc, analysis: AskAnalysis) -> SearchHit {
    switch doc.kind {
    case .transcript:
        return SearchHit(
            source: doc.source,
            segmentID: doc.segmentID,
            title: doc.title,
            text: askExcerpt(from: doc.rawText, analysis: analysis),
            timestamp: doc.timestamp,
            locale: doc.locale
        )
    case .note:
        return SearchHit(
            source: doc.source,
            segmentID: nil,
            title: doc.title,
            text: askExcerpt(from: doc.rawText, analysis: analysis),
            timestamp: doc.timestamp,
            locale: nil,
            kind: .note
        )
    case .fact:
        return SearchHit(
            source: doc.source,
            segmentID: doc.segmentID,
            title: doc.title,
            text: askExcerpt(from: doc.rawText, analysis: analysis),
            timestamp: doc.timestamp,
            locale: nil,
            kind: .fact,
            fact: doc.factInfo
        )
    case .task:
        return SearchHit(
            source: doc.source,
            segmentID: doc.segmentID,
            title: doc.title,
            text: doc.taskText ?? doc.rawText,
            timestamp: doc.timestamp,
            locale: doc.locale,
            kind: .task,
            task: doc.taskInfo
        )
    }
}

#if DEBUG
extension MemorySearch {
    /// Deterministic self-checks for retrieval, evidence, prompt building,
    /// answer parsing, and staleness validation. Returns one line per check,
    /// prefixed "PASS" or "FAIL". Fixtures are built through the shared
    /// contracts exactly like production data: MeetingRecord(id:title:
    /// createdAt:passes:) whose `segments` are derived, NoteRecord, MemoryLink.
    /// Derived segment IDs below: planning en-US:0 "Keep the API…",
    /// zh-CN:0 "…五台…", zh-CN:1 "…五十台…"; battery en-US:0 "battery test…".
    static func runSelfChecks() -> [String] {
        let planningID = UUID(uuidString: "47AE74E8-1E48-43C5-9904-B6062964D9A1")!
        let batteryID = UUID(uuidString: "07BCE3F6-B731-426A-A3AB-D9DE4A242E5B")!
        let noteID = UUID(uuidString: "11CE8BAA-5D9E-4F9B-9C2F-0A1B2C3D4E5F")!

        let keepAPIText = "Keep the API and remove the export button."
        let planning = MeetingRecord(
            id: planningID,
            title: "Prototype planning",
            createdAt: Date(timeIntervalSince1970: 1_797_244_800),
            passes: [
                MeetingTranscriptPass(locale: "en-US", seconds: 0, text: "[0.0s] \(keepAPIText)"),
                MeetingTranscriptPass(
                    locale: "zh-CN",
                    seconds: 0,
                    text: "[4.0s] 第一批先做五台，不是五十台。\n[9.5s] 生产计划改成五十台设备。"
                )
            ]
        )
        let battery = MeetingRecord(
            id: batteryID,
            title: "Battery review",
            createdAt: Date(timeIntervalSince1970: 1_797_331_200),
            passes: [
                MeetingTranscriptPass(locale: "en-US", seconds: 0, text: "[1.0s] The battery test still needs an owner.")
            ]
        )
        let followUp = NoteRecord(
            id: noteID,
            title: "Export button follow-up",
            body: "Ask design to remove the export button in the next build.",
            modifiedAt: Date(timeIntervalSince1970: 1_797_400_000),
            links: [MemoryLink(kind: .meeting, id: planningID)]
        )
        let meetings = [planning, battery]
        let notes = [followUp]

        var results: [String] = []
        func check(_ name: String, _ condition: Bool) {
            results.append((condition ? "PASS" : "FAIL") + " — " + name)
        }

        // Retrieval
        check(
            "blank queries return no hits",
            MemorySearch.hits(query: "", meetings: meetings, notes: notes).isEmpty
                && MemorySearch.hits(query: "   ", meetings: meetings, notes: notes).isEmpty
        )
        check("nonpositive limits return no hits", MemorySearch.hits(query: "API", meetings: meetings, notes: notes, limit: 0).isEmpty)

        let apiHits = MemorySearch.hits(query: "API", meetings: meetings, notes: notes)
        check(
            "English term matches the correct segment",
            apiHits.count == 1 && apiHits[0].source.id == planningID && apiHits[0].segmentID == "en-US:0" && apiHits[0].locale == "en-US" && apiHits[0].timestamp == "0.0s"
        )
        check("English hit excerpt contains the term", apiHits.first?.text.contains("API") == true)
        check("English search is case-insensitive", MemorySearch.hits(query: "api", meetings: meetings, notes: notes).first?.segmentID == "en-US:0")

        let exactTitleHits = MemorySearch.hits(query: "Prototype planning", meetings: meetings, notes: notes)
        check(
            "exact title with no segment match opens the meeting itself",
            exactTitleHits.count == 1 && exactTitleHits[0].source.id == planningID && exactTitleHits[0].segmentID == nil && exactTitleHits[0].text.contains("Keep the API")
        )

        let batteryHits = MemorySearch.hits(query: "Battery review", meetings: meetings, notes: notes)
        check("title match with segment cites the segment", batteryHits.first?.source.id == batteryID && batteryHits.first?.segmentID == "en-US:0")

        let supplierHits = MemorySearch.hits(query: "Supplier", meetings: meetings, notes: notes)
        check("no matches return empty", supplierHits.isEmpty)

        let fiveHits = MemorySearch.hits(query: "五台", meetings: meetings, notes: notes)
        check("Mandarin substring matches the correct segment", fiveHits.count == 1 && fiveHits[0].segmentID == "zh-CN:0" && fiveHits[0].locale == "zh-CN")

        // 五台 is not contiguous inside 五十台, so only the segment that says
        // 五台 matches; querying 五十台 matches every segment that says it.
        let fiftyHits = MemorySearch.hits(query: "五十台", meetings: meetings, notes: notes)
        check(
            "Mandarin substring distinguishes 五台 from 五十台",
            fiftyHits.count == 2 && fiftyHits.map(\.segmentID) == ["zh-CN:0", "zh-CN:1"]
        )
        check("Mandarin hit excerpt contains the phrase", fiftyHits.first?.text.contains("五十台") == true)

        let mixedHits = MemorySearch.hits(query: "API 五台", meetings: meetings, notes: notes)
        check(
            "mixed English/Mandarin query matches both sides",
            mixedHits.count == 2 && Set(mixedHits.compactMap(\.segmentID)) == ["en-US:0", "zh-CN:0"]
        )

        let noteHits = MemorySearch.hits(query: "export button", meetings: meetings, notes: notes)
        let noteHit = noteHits.first { if case .note = $0.source.kind { return true } else { return false } }
        check(
            "notes match and stay distinguishable from transcripts",
            noteHit != nil && noteHit?.segmentID == nil && noteHit?.locale == nil && noteHit?.timestamp != nil && noteHit?.title == "Export button follow-up"
        )
        check("strong note match outranks weaker segment match", noteHits.first?.source.id == noteID)

        check("hits are unique per segment and honor limits", MemorySearch.hits(query: "台", meetings: meetings, notes: notes, limit: 1).count == 1)

        let firstCall = MemorySearch.hits(query: "台", meetings: meetings, notes: notes)
        let secondCall = MemorySearch.hits(query: "台", meetings: meetings, notes: notes)
        check(
            "identical inputs produce identical ranked output",
            firstCall == secondCall && firstCall.map(\.segmentID) == ["zh-CN:0", "zh-CN:1"]
        )

        // Evidence
        let exportHits = MemorySearch.hits(query: "export button", meetings: meetings, notes: notes)
        let evidence = MemorySearch.evidence(from: exportHits, meetings: meetings, limit: 8)
        check(
            "evidence uses only transcript hits and is numbered",
            evidence.count == 1 && evidence[0].number == 1 && evidence[0].sourceText == keepAPIText
        )
        check(
            "evidence is bounded",
            MemorySearch.evidence(from: firstCall, meetings: meetings, limit: 1).count == 1
        )

        // Prompt
        let prompt = MemorySearch.askPrompt(question: "What did we decide about the export button?", evidence: evidence)
        check(
            "prompt contains question, numbered evidence, and citation rules",
            prompt.contains("Question: What did we decide about the export button?")
                && prompt.contains("[1] Prototype planning")
                && prompt.contains(keepAPIText)
                && prompt.contains("CITATIONS:")
        )
        check(
            "prompt is deterministic",
            prompt == MemorySearch.askPrompt(question: "What did we decide about the export button?", evidence: evidence)
        )

        // Parsing
        let parsed = MemorySearch.parseAnswer("ANSWER: Keep the API and remove the export button.\nCITATIONS: 1", evidenceCount: 3)
        check(
            "parser extracts answer and citations",
            parsed?.citations == [1] && parsed?.abstained == false && parsed?.text.contains("Keep the API") == true
        )
        let multiple = MemorySearch.parseAnswer("ANSWER: Both changes are recorded.\nCITATIONS: 1, 3", evidenceCount: 3)
        check("parser keeps multiple citations", multiple?.citations == [1, 3])
        check("invalid citation references are discarded", MemorySearch.parseAnswer("ANSWER: Something.\nCITATIONS: 9", evidenceCount: 3) == nil)
        let mixedCitations = MemorySearch.parseAnswer("ANSWER: Something.\nCITATIONS: 9, 2", evidenceCount: 3)
        check("valid citations survive when others are invalid", mixedCitations?.citations == [2])
        check("missing citation line is rejected", MemorySearch.parseAnswer("ANSWER: Something.", evidenceCount: 3) == nil)
        check("missing answer is rejected", MemorySearch.parseAnswer("CITATIONS: 1", evidenceCount: 3) == nil)
        let abstained = MemorySearch.parseAnswer("ANSWER: Insufficient evidence", evidenceCount: 3)
        check("explicit abstention is recognized", abstained?.abstained == true && abstained?.citations.isEmpty == true)
        check("empty answer is rejected", MemorySearch.parseAnswer("ANSWER:   \nCITATIONS: 1", evidenceCount: 3) == nil)
        check("no evidence means no answer", MemorySearch.parseAnswer("ANSWER: x\nCITATIONS: 1", evidenceCount: 0) == nil)

        // Staleness — edited, renamed, and deleted sources all conflict.
        check("unchanged sources validate", MemorySearch.validate(evidence, meetings: meetings) == [true])
        let editedMeeting = MeetingRecord(
            id: planningID,
            title: planning.title,
            createdAt: planning.createdAt,
            passes: [
                MeetingTranscriptPass(locale: "en-US", seconds: 0, text: "[0.0s] Keep the API and remove the share button."),
                planning.passes[1]
            ]
        )
        check("edited transcript text conflicts", MemorySearch.validate(evidence, meetings: [editedMeeting, battery]) == [false])
        let renamedMeeting = MeetingRecord(
            id: planningID,
            title: "Renamed planning",
            createdAt: planning.createdAt,
            passes: planning.passes
        )
        check("renamed meeting conflicts", MemorySearch.validate(evidence, meetings: [renamedMeeting, battery]) == [false])
        check("deleted meeting conflicts", MemorySearch.validate(evidence, meetings: [battery]) == [false])

        // MARK: Personal vocabulary (Gate 2, U2)
        //
        // Alias and canonical match each other in both directions, case-
        // insensitively, in transcripts and notes; stored text is untouched;
        // an empty vocabulary reproduces the plain-literal behaviour above.
        let aliasToCanonical = VocabularyEntry(alias: "power test", canonical: "battery test")
        let canonicalToAlias = VocabularyEntry(alias: "export button", canonical: "share sheet")
        let plainTerm = VocabularyEntry(alias: "API", canonical: "API")
        let unrelatedTerm = VocabularyEntry(alias: "Kopi", canonical: "coffee")

        let aliasHits = MemorySearch.hits(
            query: "power test", meetings: meetings, notes: notes, vocabulary: [aliasToCanonical]
        )
        check(
            "vocabulary: an alias query finds the canonical text",
            aliasHits.contains { $0.source.id == batteryID && $0.segmentID == "en-US:0" }
        )
        let canonicalHits = MemorySearch.hits(
            query: "share sheet", meetings: meetings, notes: notes, vocabulary: [canonicalToAlias]
        )
        check(
            "vocabulary: a canonical query finds the alias text",
            canonicalHits.contains { $0.source.id == planningID && $0.segmentID == "en-US:0" }
        )
        check(
            "vocabulary: matching is case-insensitive",
            MemorySearch.hits(query: "SHARE SHEET", meetings: meetings, notes: notes, vocabulary: [canonicalToAlias])
                .contains { $0.segmentID == "en-US:0" }
                && MemorySearch.hits(query: "POWER TEST", meetings: meetings, notes: notes, vocabulary: [aliasToCanonical])
                    .contains { $0.source.id == batteryID }
        )
        check(
            "vocabulary: excerpt shows the stored words, not the alias",
            canonicalHits.first(where: { $0.source.id == planningID && $0.segmentID == "en-US:0" })
                .map { $0.text.contains("export button") } == true
        )
        check(
            "vocabulary: empty list leaves literal search unchanged",
            MemorySearch.hits(query: "share sheet", meetings: meetings, notes: notes).isEmpty
        )
        check(
            "vocabulary: an unrelated entry invents no match",
            MemorySearch.hits(query: "coffee", meetings: meetings, notes: notes, vocabulary: [unrelatedTerm]).isEmpty
        )
        check(
            "vocabulary: plain extra term keeps its literal match",
            MemorySearch.hits(query: "api", meetings: meetings, notes: notes, vocabulary: [plainTerm, canonicalToAlias])
                .first?.segmentID == "en-US:0"
        )
        let noteAlias = VocabularyEntry(alias: "control removal", canonical: "export button")
        let noteAliasHits = MemorySearch.hits(
            query: "control removal", meetings: meetings, notes: notes, vocabulary: [noteAlias]
        )
        check(
            "vocabulary: notes match aliases too",
            noteAliasHits.contains { hit in
                if case .note = hit.source.kind { return hit.source.id == noteID } else { return false }
            } && noteAliasHits.contains { $0.segmentID == "en-US:0" }
        )
        check(
            "vocabulary: blank and duplicate entries are ignored",
            PersonalVocabulary.sanitized([
                VocabularyEntry(alias: "  ", canonical: "x"),
                VocabularyEntry(alias: "Kopi", canonical: "   "),
                VocabularyEntry(alias: "kopi", canonical: "KOPI")
            ]) == [VocabularyEntry(alias: "Kopi", canonical: "Kopi")]
        )
        check(
            "vocabulary: two aliases for one canonical resolve both ways",
            PersonalVocabulary.equivalents(from: [
                VocabularyEntry(alias: "Jenius", canonical: "Genius"),
                VocabularyEntry(alias: "Genius app", canonical: "genius")
            ])["jenius"]?.contains("Genius") == true
                && PersonalVocabulary.equivalents(from: [
                    VocabularyEntry(alias: "Jenius", canonical: "Genius"),
                    VocabularyEntry(alias: "Genius app", canonical: "genius")
                ])["genius"]?.contains("Jenius") == true
        )
        let planningSegmentsBefore = planning.segments
        _ = MemorySearch.hits(
            query: "share sheet",
            meetings: meetings,
            notes: notes,
            vocabulary: [aliasToCanonical, canonicalToAlias, noteAlias]
        )
        check(
            "vocabulary: stored transcript text is never rewritten",
            planning.segments == planningSegmentsBefore
        )

        // MARK: One chronological timeline (Gate 2, U2)
        //
        // Every pass appears once, in `chronologicalSegments` order, with
        // overlap groups computed from recorded stamps only. No speaker is
        // invented, nothing is merged, and untimed lines keep an honest place.
        let mixed = MeetingRecord(
            id: UUID(uuidString: "6E0F6A1B-2C3D-4E5F-8A9B-0C1D2E3F4A5B")!,
            title: "Mixed speech",
            createdAt: Date(timeIntervalSince1970: 1_797_500_000),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US",
                    seconds: 0,
                    text: "[0.0s] Keep the API.\n[4.0s] and remove the export button.\n[12.0s] Thank you."
                ),
                MeetingTranscriptPass(
                    locale: "zh-CN",
                    seconds: 0,
                    text: "[4.0-7.0s] 但是移除 export button。\n[12.0-13.0s] Thank you.\n[20.0s] 五台。"
                ),
                MeetingTranscriptPass(locale: "en-SG", seconds: 0, text: "no stamp here")
            ]
        )
        let mixedRows = mixed.timelineRows
        check(
            "timeline: every pass appears exactly once, in timeline order",
            mixedRows.map(\.id) == mixed.chronologicalSegments.map(\.id)
                && Set(mixedRows.map(\.id)).count == mixedRows.count
                && mixedRows.count == mixed.segments.count
        )
        check(
            "timeline: an untimed line keeps its honest slot and no group",
            mixedRows.first?.segment.locale == "en-SG"
                && mixedRows.first?.segment.timing == nil
                && mixedRows.first?.startsGroup == true
                && mixedRows.first?.isOverlapping == false
        )
        let overlapRows = mixedRows.filter { $0.isOverlapping }
        check(
            "timeline: overlapping passes are grouped, not merged",
            overlapRows.count == 4
                && overlapRows.allSatisfy { Set($0.groupLocales) == ["en-US", "zh-CN"] }
                && overlapRows.filter(\.startsGroup).count == 2
                && overlapRows.first?.groupIndex == overlapRows[1].groupIndex
                && overlapRows[2].groupIndex == overlapRows[3].groupIndex
                && overlapRows[0].groupIndex != overlapRows[2].groupIndex
        )
        check(
            "timeline: exact duplicates are marked bilingual and still both shown",
            mixedRows.filter(\.isBilingual).count == 2
                && mixedRows.filter(\.isBilingual).allSatisfy { $0.segment.text == "Thank you." }
                && mixedRows.filter(\.isBilingual).count == Set(mixedRows.filter(\.isBilingual).map(\.id)).count
        )
        check(
            "timeline: no speaker is invented by a second pass",
            mixedRows.allSatisfy { $0.segment.speakerOrdinal == nil && $0.segment.speakerLabel == nil }
        )
        check(
            "timeline: an empty meeting has no rows",
            MeetingRecord(
                id: UUID(uuidString: "5D1E2F3A-4B5C-4D6E-9F70-8192A3B4C5D6")!,
                title: "Empty",
                createdAt: Date(timeIntervalSince1970: 0),
                passes: []
            ).timelineRows.isEmpty
        )

        // MARK: Off-main snapshot retrieval and request keying (Build 33, A3)
        let baseSnapshot = SearchSnapshot(meetings: meetings, notes: notes)
        let plainOutcome = baseSnapshot.outcome(query: "export button", filters: .none)
        check(
            "snapshot: outcome matches direct hits and skips browse when no filter is active",
            plainOutcome.hits == MemorySearch.hits(query: "export button", meetings: meetings, notes: notes)
                && plainOutcome.browseHits.isEmpty
        )
        let vocabularySnapshot = SearchSnapshot(
            meetings: meetings,
            notes: notes,
            vocabulary: [aliasToCanonical, canonicalToAlias, noteAlias]
        )
        let allActive = SearchFilters(
            dateRange: SearchDateRange(
                start: Date(timeIntervalSince1970: 1_797_244_800),
                end: Date(timeIntervalSince1970: 1_797_331_200 + 86_400),
                expression: DateExpression(
                    matchedText: "last week",
                    kind: .lastWeek,
                    displayName: "last week",
                    language: .english
                ),
                label: "test range"
            ),
            sources: .all
        )
        let filteredOutcome = vocabularySnapshot.outcome(query: "supplier", filters: allActive)
        check(
            "snapshot: carried vocabulary and filters match direct retrieval and include browse rows when keywords miss",
            filteredOutcome.hits == MemorySearch.hits(
                query: "supplier", meetings: meetings, notes: notes,
                vocabulary: vocabularySnapshot.vocabulary, filters: allActive
            )
                && filteredOutcome.hits.isEmpty
                && filteredOutcome.browseHits == MemorySearch.browsing(
                    meetings: meetings, notes: notes,
                    vocabulary: vocabularySnapshot.vocabulary, filters: allActive
                )
                && !filteredOutcome.browseHits.isEmpty
        )
        let matchedOutcome = vocabularySnapshot.outcome(query: "share sheet", filters: allActive)
        check(
            "snapshot: vocabulary is carried into off-main retrieval and matched keywords skip the browse pass",
            matchedOutcome.hits == MemorySearch.hits(
                query: "share sheet", meetings: meetings, notes: notes,
                vocabulary: vocabularySnapshot.vocabulary, filters: allActive
            )
                && !matchedOutcome.hits.isEmpty
                && matchedOutcome.browseHits.isEmpty
        )
        let dateOnlyOutcome = baseSnapshot.outcome(query: "", filters: allActive)
        check(
            "snapshot: a filter-only query returns the filtered browse rows as hits",
            dateOnlyOutcome.hits == MemorySearch.browsing(
                meetings: meetings, notes: notes, filters: allActive
            )
                && !dateOnlyOutcome.hits.isEmpty
                && dateOnlyOutcome.browseHits.isEmpty
        )

        let baseRequest = SearchRequest(query: "API", filters: .none, libraryRevision: 4)
        check(
            "request key: equal for identical certified inputs and different for query, filter or library changes",
            baseRequest == SearchRequest(query: "API", filters: .none, libraryRevision: 4)
                && baseRequest != SearchRequest(query: "API 五台", filters: .none, libraryRevision: 4)
                && baseRequest != SearchRequest(query: "API", filters: SearchFilters(sources: .notes), libraryRevision: 4)
                && baseRequest != SearchRequest(query: "API", filters: .none, libraryRevision: 5)
        )

        return results
    }
}
#endif
