import Foundation

// Persistent Ask chat history (Gate 4, R6).
//
// Foundation only: no store, no model, no UI, no network, so the whole
// session/turn model and its staleness rules can be checked on a host.
//
// Shape and guarantees (deliberate):
// - Additive on the library envelope (`chatSessions: [ChatSession]?`), like
//   `facts` / `recaps`: a library written before this type existed decodes
//   unchanged, and nil re-encodes with no key.
// - Decode-tolerant field by field: every turn/citation/session initializer
//   reads with a fallback, so one older or partial record can never make the
//   whole envelope unreadable. A scope kind written by a later build decodes
//   as `.library` instead of failing.
// - A session is scoped by day, meeting, topic or the whole library, and one
//   scope keeps at most one live session per local day, which is what makes
//   a follow-up question land in the same session without asking.
// - A written turn stores the question, the answer, the citation ids and the
//   exact quoted source text it cited. Staleness is decided two ways: the
//   persisted `stale` flag (set the moment a cited source is deleted, in the
//   same library write) and `isStale(in:notes:)`, which also catches a source
//   that was edited or renamed afterwards.
// - Previews are content-free by construction. `ChatPreview` carries only the
//   scope *kind* label, a turn count and a timestamp — never a question, an
//   answer, a topic or a meeting name — so a locked-screen notification can
//   use it without leaking meeting content.
// - Bounded: the newest `maximumSessions` sessions and the newest
//   `maximumTurnsPerSession` turns per session survive pruning, so chat
//   history cannot grow the envelope without limit.

// MARK: - Scope

/// What one chat session is about. Stored as a small, tolerant keyed record
/// rather than a Swift enum payload so an unknown scope from a later build
/// decodes as `.library` instead of breaking the library read.
struct ChatScope: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case day
        case meeting
        case topic
        case library
    }

    var kind: Kind
    var dayKey: String?
    var meetingID: UUID?
    var topic: String?

    init(kind: Kind = .library, dayKey: String? = nil, meetingID: UUID? = nil, topic: String? = nil) {
        self.kind = kind
        self.dayKey = dayKey
        self.meetingID = meetingID
        self.topic = topic
    }

    static func day(_ dayKey: String) -> ChatScope {
        ChatScope(kind: .day, dayKey: dayKey)
    }

    static func meeting(_ meetingID: UUID) -> ChatScope {
        ChatScope(kind: .meeting, meetingID: meetingID)
    }

    static func topic(_ topic: String) -> ChatScope {
        ChatScope(kind: .topic, topic: topic)
    }

    static let library = ChatScope(kind: .library)

    /// Stable identity of one scope, used to decide whether a follow-up
    /// belongs to the existing session.
    var identity: String {
        switch kind {
        case .day: return "day:\(dayKey ?? "")"
        case .meeting: return "meeting:\(meetingID?.uuidString ?? "")"
        case .topic: return "topic:\(topic?.lowercased() ?? "")"
        case .library: return "library"
        }
    }

    /// Content-free label ("Day chat"), safe for a preview.
    var kindLabel: String {
        switch kind {
        case .day: return "Day chat"
        case .meeting: return "Meeting chat"
        case .topic: return "Topic chat"
        case .library: return "Library chat"
        }
    }

    /// Content-bearing description ("Product X launch"). Never put this in a
    /// preview or a lock-screen notification.
    var displayName: String {
        switch kind {
        case .day:
            return dayKey.map { "Chat · \($0)" } ?? "Day chat"
        case .meeting:
            return "Meeting chat"
        case .topic:
            let trimmed = topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "Topic chat" : trimmed
        case .library:
            return "Library chat"
        }
    }
}

extension ChatScope: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case dayKey
        case meetingID
        case topic
    }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        let rawKind = (try? container?.decode(String.self, forKey: .kind)) ?? nil
        kind = rawKind.flatMap(Kind.init(rawValue:)) ?? .library
        dayKey = (try? container?.decode(String.self, forKey: .dayKey)) ?? nil
        meetingID = (try? container?.decode(UUID.self, forKey: .meetingID)) ?? nil
        topic = (try? container?.decode(String.self, forKey: .topic)) ?? nil
        // An unknown kind carries no meaning; keep the record honest.
        if kind == .library {
            dayKey = nil
            meetingID = nil
            topic = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind.rawValue, forKey: .kind)
        // Only the field the kind actually uses is written, so two scopes
        // that are equal encode identically.
        switch kind {
        case .day: try container.encode(dayKey ?? "", forKey: .dayKey)
        case .meeting: try container.encode(meetingID, forKey: .meetingID)
        case .topic: try container.encode(topic ?? "", forKey: .topic)
        case .library: break
        }
    }
}

// MARK: - Citations

/// Why a stored turn is marked stale.
enum ChatStaleReason: String, Codable, Equatable, Sendable {
    case sourceDeleted
    case sourceChanged
}

/// One source a stored answer cited: the record, the exact segment, and the
/// verbatim text it quoted. Keeping the quote is what lets a later correction
/// be detected without re-running the question.
struct ChatCitation: Codable, Identifiable, Equatable, Sendable {
    var kind: MemoryKind
    var sourceID: UUID
    var segmentID: String?
    /// The source title at answer time; empty means "do not check the title".
    var title: String
    /// The cited line verbatim at answer time; empty means "no quote check".
    var quotedText: String
    /// Set only when the cited evidence is a reviewable memory fact. The
    /// underlying `kind`/`sourceID` then name the fact's provenance when it has
    /// one (so deleting that record still marks the turn stale through the
    /// existing hooks); a manual fact with no provenance uses its own id with
    /// `kind == .note` only as a placeholder and is never opened as a note.
    var factID: UUID? = nil

    init(
        kind: MemoryKind = .meeting,
        sourceID: UUID,
        segmentID: String? = nil,
        title: String = "",
        quotedText: String = "",
        factID: UUID? = nil
    ) {
        self.kind = kind
        self.sourceID = sourceID
        self.segmentID = segmentID
        self.title = title
        self.quotedText = quotedText
        self.factID = factID
    }

    var id: String {
        "\(kind.rawValue):\(sourceID.uuidString):\(segmentID ?? "record")"
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case sourceID
        case segmentID
        case title
        case quotedText
        case factID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = (try? container.decode(MemoryKind.self, forKey: .kind)) ?? .meeting
        sourceID = (try? container.decode(UUID.self, forKey: .sourceID)) ?? UUID()
        segmentID = (try? container.decode(String.self, forKey: .segmentID)) ?? nil
        title = (try? container.decode(String.self, forKey: .title)) ?? ""
        quotedText = (try? container.decode(String.self, forKey: .quotedText)) ?? ""
        factID = (try? container.decode(UUID.self, forKey: .factID)) ?? nil
    }

    /// Whether this citation still points at the evidence it quoted.
    ///
    /// `facts` is optional so existing callers keep their exact behaviour:
    /// without the fact list a fact citation can only rely on the persisted
    /// stale flag (set by the deletion hooks); with it, the fact must still
    /// exist, still be unrejected, keep the quoted text and have current
    /// provenance.
    func isCurrent(
        in meetings: [MeetingRecord],
        notes: [NoteRecord],
        facts: [MemoryFact]? = nil
    ) -> Bool {
        if let factID {
            guard let facts else { return true }
            guard let fact = facts.first(where: { $0.id == factID }),
                  fact.state != .rejected
            else { return false }
            if !quotedText.isEmpty, fact.text != quotedText { return false }
            if let source = fact.source {
                switch source.kind {
                case .meeting:
                    guard let meeting = meetings.first(where: { $0.id == source.recordID }) else {
                        return false
                    }
                    if let segmentID = source.segmentID {
                        guard let segment = meeting.segments.first(where: { $0.id == segmentID }) else {
                            return false
                        }
                        if let evidence = fact.evidence, !evidence.isEmpty,
                           !segment.text.contains(evidence) {
                            return false
                        }
                    }
                case .note:
                    guard let note = notes.first(where: { $0.id == source.recordID }) else {
                        return false
                    }
                    if let evidence = fact.evidence, !evidence.isEmpty,
                       !note.body.contains(evidence) {
                        return false
                    }
                }
            }
            return true
        }
        switch kind {
        case .meeting:
            guard let meeting = meetings.first(where: { $0.id == sourceID }) else { return false }
            if !title.isEmpty, meeting.title != title { return false }
            guard let segmentID else { return true }
            guard let segment = meeting.segments.first(where: { $0.id == segmentID }) else { return false }
            return quotedText.isEmpty || segment.text == quotedText
        case .note:
            guard let note = notes.first(where: { $0.id == sourceID }) else { return false }
            if !title.isEmpty, note.title != title { return false }
            return quotedText.isEmpty || note.body.contains(quotedText)
        }
    }

    /// Whether the cited record itself is gone (as opposed to changed).
    func sourceExists(in meetings: [MeetingRecord], notes: [NoteRecord]) -> Bool {
        switch kind {
        case .meeting: return meetings.contains { $0.id == sourceID }
        case .note: return notes.contains { $0.id == sourceID }
        }
    }
}

// MARK: - Turn

/// One stored question and its answer, with the citations the answer was
/// validated against when it was written.
struct ChatTurn: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var question: String
    var answer: String
    /// True when the answer was an explicit "insufficient evidence" reply.
    /// Abstained turns are never used as follow-up context.
    var abstained: Bool
    var citations: [ChatCitation]
    var createdAt: Date
    /// Persisted staleness marker, set when a cited source is deleted.
    var stale: Bool
    var staleReason: ChatStaleReason?

    init(
        id: UUID = UUID(),
        question: String,
        answer: String,
        abstained: Bool = false,
        citations: [ChatCitation] = [],
        createdAt: Date = Date(),
        stale: Bool = false,
        staleReason: ChatStaleReason? = nil
    ) {
        self.id = id
        self.question = question
        self.answer = answer
        self.abstained = abstained
        self.citations = citations
        self.createdAt = createdAt
        self.stale = stale
        self.staleReason = staleReason
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case question
        case answer
        case abstained
        case citations
        case createdAt
        case stale
        case staleReason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        question = (try? container.decode(String.self, forKey: .question)) ?? ""
        answer = (try? container.decode(String.self, forKey: .answer)) ?? ""
        abstained = (try? container.decode(Bool.self, forKey: .abstained)) ?? false
        citations = (try? container.decode([ChatCitation].self, forKey: .citations)) ?? []
        createdAt = (try? container.decode(Date.self, forKey: .createdAt))
            ?? Date(timeIntervalSinceReferenceDate: 0)
        stale = (try? container.decode(Bool.self, forKey: .stale)) ?? false
        staleReason = (try? container.decode(ChatStaleReason.self, forKey: .staleReason)) ?? nil
    }

    /// True when the stored flag is set or any cited source no longer matches
    /// the evidence the answer was written from. A deleted source always
    /// shows a stale marker rather than a silently dangling citation.
    func isStale(
        in meetings: [MeetingRecord],
        notes: [NoteRecord],
        facts: [MemoryFact]? = nil
    ) -> Bool {
        if stale { return true }
        return citations.contains { !$0.isCurrent(in: meetings, notes: notes, facts: facts) }
    }

    /// Whether this turn cited a particular record (used by the deletion hook
    /// before the record is removed).
    func cites(_ link: MemoryLink) -> Bool {
        citations.contains { $0.kind == link.kind && $0.sourceID == link.id }
    }
}

// MARK: - Session

/// One chat session: its scope and the turns asked in it, oldest first.
struct ChatSession: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var scope: ChatScope
    /// Content-free title: the scope kind plus (for a day scope) the day key.
    /// Never a question. Kept so a history list can group sessions without
    /// reading their turns.
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var turns: [ChatTurn]

    init(
        id: UUID = UUID(),
        scope: ChatScope = .library,
        title: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        turns: [ChatTurn] = []
    ) {
        self.id = id
        self.scope = scope
        self.title = title ?? ChatHistory.title(for: scope)
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.turns = turns
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case scope
        case title
        case createdAt
        case updatedAt
        case turns
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        scope = (try? container.decode(ChatScope.self, forKey: .scope)) ?? .library
        title = (try? container.decode(String.self, forKey: .title))
            ?? ChatHistory.title(for: scope)
        createdAt = (try? container.decode(Date.self, forKey: .createdAt))
            ?? Date(timeIntervalSinceReferenceDate: 0)
        updatedAt = (try? container.decode(Date.self, forKey: .updatedAt)) ?? createdAt
        turns = (try? container.decode([ChatTurn].self, forKey: .turns)) ?? []
    }

    var answeredTurns: [ChatTurn] { turns.filter { !$0.abstained } }

    func hasStaleTurns(
        in meetings: [MeetingRecord],
        notes: [NoteRecord],
        facts: [MemoryFact]? = nil
    ) -> Bool {
        turns.contains { $0.isStale(in: meetings, notes: notes, facts: facts) }
    }
}

// MARK: - Preview

/// Content-free chat summary for a list row or a notification. Deliberately
/// carries no question, answer, topic or meeting name: only the scope kind,
/// a count and a time, because Gate 4 forbids meeting content on a locked
/// screen.
struct ChatPreview: Equatable, Sendable {
    var kindLabel: String
    var turnCount: Int
    var updatedAt: Date

    /// "Library chat · 3 questions". Safe for a locked screen by construction.
    var lockScreenText: String {
        let noun = turnCount == 1 ? "question" : "questions"
        return "\(kindLabel) · \(turnCount) \(noun)"
    }
}

// MARK: - History operations

/// Pure operations over the stored session list. Deterministic: the same
/// inputs and timestamp always produce the same list, so a repeated write is
/// a no-op and the library does not churn.
enum ChatHistory {
    /// Bound on stored sessions (newest win). Older sessions are dropped on
    /// prune rather than growing the envelope forever.
    static let maximumSessions = 40
    /// Bound on turns kept per session (newest win).
    static let maximumTurnsPerSession = 24
    /// Character budget per session. The envelope is rewritten on every
    /// pending-capture checkpoint, so chat history is kept small on purpose:
    /// the newest turns win and the oldest are dropped to stay under this.
    static let maximumCharactersPerSession = 24_000
    /// How many earlier answered turns feed a follow-up's context.
    static let maximumFollowUpTurns = 2
    /// Character cap for the whole follow-up context block.
    static let maximumContextCharacters = 900
    /// Character cap for one stored question or answer.
    static let maximumTextCharacters = 2_000

    // MARK: Titles

    /// Content-free session title from its scope.
    static func title(for scope: ChatScope) -> String {
        switch scope.kind {
        case .day:
            return scope.dayKey.map { "Chat · \($0)" } ?? "Day chat"
        case .meeting:
            return "Meeting chat"
        case .topic:
            let trimmed = scope.topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? "Topic chat" : String(trimmed.prefix(60))
        case .library:
            return "Library chat"
        }
    }

    // MARK: Recording

    /// Builds one turn from an Ask result. Text is trimmed and capped; an
    /// empty question is still stored verbatim (trimmed) so history never
    /// silently loses what the user typed.
    static func turn(
        question: String,
        answer: String,
        abstained: Bool = false,
        citations: [ChatCitation] = [],
        at date: Date = Date()
    ) -> ChatTurn {
        ChatTurn(
            question: capped(question),
            answer: capped(answer),
            abstained: abstained,
            citations: citations,
            createdAt: date
        )
    }

    /// Adds a turn to the session for `scope`, creating a session when none is
    /// live for it today. Returns the resulting list and the session id, so
    /// the caller can keep showing the same conversation.
    ///
    /// Follow-up continuity rule when `sessionID` is nil: the newest session
    /// with the same scope whose `updatedAt` is on the same local day is
    /// reused; otherwise a new session starts. That keeps one day's questions
    /// together without letting a chat from last week silently absorb today's.
    ///
    /// When `sessionID` is non-nil the turn belongs to that exact session (the
    /// conversation the user opened, even if its last turn was on an earlier
    /// day) as long as the session still exists and its scope still matches.
    /// A missing or scope-mismatched explicit id never appends to a different
    /// existing thread: it starts a new session under `scope`, and the
    /// returned id tells the caller that happened. The store validates the
    /// explicit id before calling and throws instead of silently moving to
    /// another thread.
    static func appending(
        _ turn: ChatTurn,
        to sessions: [ChatSession],
        scope: ChatScope,
        sessionID: UUID? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (sessions: [ChatSession], sessionID: UUID) {
        let today = SearchDateRange.dayKey(for: now, calendar: calendar)
        var working = sessions

        if let explicit = sessionID {
            if let index = working.firstIndex(where: {
                $0.id == explicit && $0.scope.identity == scope.identity
            }) {
                working[index].turns.append(turn)
                working[index].updatedAt = now
                return (pruning(working), explicit)
            }
            var session = ChatSession(scope: scope, createdAt: now, updatedAt: now, turns: [turn])
            session.title = title(for: scope)
            working.append(session)
            return (pruning(working), session.id)
        }

        if let index = working.indices
            .filter({ working[$0].scope.identity == scope.identity })
            .filter({ SearchDateRange.dayKey(for: working[$0].updatedAt, calendar: calendar) == today })
            .max(by: { working[$0].updatedAt < working[$1].updatedAt }) {
            working[index].turns.append(turn)
            working[index].updatedAt = now
            let id = working[index].id
            return (pruning(working), id)
        }

        var session = ChatSession(scope: scope, createdAt: now, updatedAt: now, turns: [turn])
        session.title = title(for: scope)
        working.append(session)
        return (pruning(working), session.id)
    }

    /// Marks every turn that cited the deleted record stale, in place. Called
    /// from the same library write that removes the source, so a deleted
    /// source can never leave an unmarked citation behind.
    static func markingDeletedSource(
        _ link: MemoryLink,
        in sessions: [ChatSession]
    ) -> [ChatSession] {
        sessions.map { session in
            var updated = session
            updated.turns = session.turns.map { turn in
                guard turn.cites(link) else { return turn }
                var marked = turn
                marked.stale = true
                marked.staleReason = .sourceDeleted
                return marked
            }
            return updated
        }
    }

    /// Same rule for a batch (erase-all of a date range, for example).
    static func markingDeletedSources(
        _ links: [MemoryLink],
        in sessions: [ChatSession]
    ) -> [ChatSession] {
        links.reduce(sessions) { result, link in
            markingDeletedSource(link, in: result)
        }
    }

    /// Marks turns stale when a cited transcript line was corrected or undone.
    /// The source still exists, so the reason is `.sourceChanged`; the answer
    /// text is kept readable instead of being rewritten or deleted.
    static func markingChangedSegment(
        _ segmentID: String,
        in sessions: [ChatSession]
    ) -> [ChatSession] {
        sessions.map { session in
            var updated = session
            updated.turns = session.turns.map { turn in
                guard turn.citations.contains(where: { $0.segmentID == segmentID }) else {
                    return turn
                }
                var marked = turn
                marked.stale = true
                marked.staleReason = .sourceChanged
                return marked
            }
            return updated
        }
    }

    // MARK: Reading

    static func session(_ id: UUID, in sessions: [ChatSession]) -> ChatSession? {
        sessions.first { $0.id == id }
    }

    /// The newest session for one scope, if any.
    static func currentSession(for scope: ChatScope, in sessions: [ChatSession]) -> ChatSession? {
        sessions
            .filter { $0.scope.identity == scope.identity }
            .max { $0.updatedAt < $1.updatedAt }
    }

    /// Content-free preview for a list row or notification.
    static func preview(for session: ChatSession) -> ChatPreview {
        ChatPreview(
            kindLabel: session.scope.kindLabel,
            turnCount: session.turns.count,
            updatedAt: session.updatedAt
        )
    }

    /// The prior conversation a follow-up question may rely on. Only answered,
    /// non-abstained turns are used; each is bounded, and the whole block is
    /// capped. Returns nil when there is nothing to carry, so a first question
    /// gets exactly the old prompt.
    static func followUpContext(
        for session: ChatSession?,
        limit: Int = maximumFollowUpTurns
    ) -> String? {
        guard let session, limit > 0 else { return nil }
        let prior = session.turns
            .filter { !$0.abstained }
            .filter { !$0.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(limit)
        guard !prior.isEmpty else { return nil }

        var lines: [String] = []
        var total = 0
        for turn in prior {
            let question = singleLine(turn.question, limit: 180)
            let answer = singleLine(turn.answer, limit: 260)
            let line = "Q: \(question)\nA: \(answer)"
            guard total + line.count <= maximumContextCharacters else { break }
            lines.append(line)
            total += line.count
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    // MARK: Deletion and pruning

    static func deleting(_ id: UUID, from sessions: [ChatSession]) -> [ChatSession] {
        sessions.filter { $0.id != id }
    }

    /// Drops empty sessions and keeps the newest bounded slice, newest first.
    /// Two bounds apply per session — a turn count and a character budget —
    /// so neither a long chat nor unusually long answers can grow the
    /// envelope without limit. The newest turn of a session always survives.
    static func pruning(_ sessions: [ChatSession]) -> [ChatSession] {
        var kept: [ChatSession] = []
        for session in sessions {
            var bounded = session
            if bounded.turns.count > maximumTurnsPerSession {
                bounded.turns = Array(bounded.turns.suffix(maximumTurnsPerSession))
            }
            var cost = bounded.turns.reduce(0) { $0 + turnCharacterCost($1) }
            while bounded.turns.count > 1, cost > maximumCharactersPerSession {
                let removed = bounded.turns.removeFirst()
                cost -= turnCharacterCost(removed)
            }
            guard !bounded.turns.isEmpty else { continue }
            kept.append(bounded)
        }
        kept.sort {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        if kept.count > maximumSessions {
            kept = Array(kept.prefix(maximumSessions))
        }
        return kept
    }

    /// What one turn costs the envelope: its text, its quoted citations and a
    /// small fixed overhead for keys and dates.
    static func turnCharacterCost(_ turn: ChatTurn) -> Int {
        let text = turn.question.count + turn.answer.count
        let quotes = turn.citations.reduce(0) { $0 + $1.title.count + $1.quotedText.count }
        return text + quotes + 120
    }

    // MARK: Text helpers

    private static func capped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maximumTextCharacters else { return trimmed }
        return String(trimmed.prefix(maximumTextCharacters)) + "…"
    }

    private static func singleLine(_ text: String, limit: Int) -> String {
        let folded = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let trimmed = folded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }
}
