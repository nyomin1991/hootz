import Foundation

// Persistent daily recaps (Gate 3, M4) and the recap-facing controls (M5).
//
// Why this file exists: the Build 12 Daily Recap computed one summary in view
// state and threw it away, so "Today" was empty until the founder pressed a
// button and every relaunch started over. M4 needs the opposite: one recap per
// local calendar day, persisted beside the meetings, refreshed automatically
// when the day's evidence changed, backfilled for missed days and late
// imports, and rebuilt (never resurrected) when a cited source is corrected or
// deleted.
//
// Design boundaries (deliberate):
// - Foundation only. No model, no network, no async, no randomness. The same
//   day, meetings, preferences and calendar always produce byte-identical text
//   and the same `inputKey`, which is what makes `refresh` idempotent. The
//   explicit "Summarize this day on-device" button still offers the model path
//   (MeetingSummary.swift); this file is the always-available extractive
//   recap that runs on launch without asking anything.
// - Never invent. Every recap line is either a stored verbatim transcript
//   sentence (a key point, an excerpt, a spotted decision/commitment) or a
//   label ("Decided:", "决定："). Labels are the only authored words, and they
//   are localized by the founder's summary-language choice.
// - Occurrence time, not processing time. A meeting belongs to the local day
//   of its `createdAt` (the moment it happened), and each passage is attributed
//   through `MeetingRecord.occurrenceDate(forCapturedSeconds:)`, which adds
//   pauses excluded from the captured timeline back as wall-clock elapsed time.
//   A session crossing midnight therefore feeds both days, and an import whose
//   date was corrected lands on the corrected day instead of the import day.
// - Never "complete" a partial day. Coverage counts eligible meetings, the
//   ones that actually landed in the text, and the ones still processing
//   (no transcript yet, plus in-flight capture/queue work the caller supplies).
//   A partial recap keeps the counts and an honest note instead of claiming the
//   day is done.
// - Staleness is explicit. `inputKey` covers the day, preferences, language and
//   every meeting's transcript revision + text hash + key-point ids. A
//   correction, rename, late transcript, deletion or preference change yields a
//   different key, so the stored recap is rebuilt from current evidence rather
//   than displayed stale. A day that no longer has any meeting drops its recap.
// - Bounded. Each day's block caps its meetings, key points and characters, so
//   an eight-hour day cannot produce an unbounded recap or an unbounded encode.

// MARK: - Summary language (M5)

/// The founder's summary-language choice. `.auto` keeps the existing script
/// heuristic (mostly Han evidence gets the Chinese prompt/labels); the explicit
/// cases override it for everything this build generates.
///
/// Persisted as a raw string in UserDefaults and stored on `DayRecap` as a
/// resolved case name, never as a Swift enum in the envelope, so an unknown
/// value written by a later build decodes as `.auto` instead of failing the
/// whole library.
enum SummaryLanguagePreference: String, CaseIterable, Identifiable, Sendable {
    case auto
    case english
    case chinese

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .english: return "English"
        case .chinese: return "中文"
        }
    }

    /// Tolerant reader for a persisted string.
    init(storedValue: String?) {
        self = SummaryLanguagePreference(rawValue: storedValue ?? "") ?? .auto
    }

    /// Resolves this preference against the evidence's own language. `.auto`
    /// keeps the caller's (script-based) fallback.
    func resolved(fallback: MeetingSummarizer.PromptLanguage) -> MeetingSummarizer.PromptLanguage {
        switch self {
        case .auto: return fallback
        case .english: return .english
        case .chinese: return .chinese
        }
    }
}

// MARK: - Recap preferences (M5)

/// How long a persisted recap may be. `.brief` keeps one key point per meeting;
/// `.standard` adds a few more points, decisions and (if enabled) action items.
enum DayRecapLength: String, CaseIterable, Identifiable, Sendable {
    case brief
    case standard

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .brief: return "Brief"
        case .standard: return "Standard"
        }
    }

    var keyPointLimit: Int {
        switch self {
        case .brief: return 1
        case .standard: return 3
        }
    }

    var decisionLimit: Int {
        switch self {
        case .brief: return 1
        case .standard: return 2
        }
    }

    var actionItemLimit: Int {
        switch self {
        case .brief: return 1
        case .standard: return 3
        }
    }

    var characterLimit: Int {
        switch self {
        case .brief: return 600
        case .standard: return 1400
        }
    }
}

/// The founder's recap preferences. `privateNotifications` is a stored
/// preference only: no notification is scheduled by this build, and meeting
/// content is never put on the lock screen. It is deliberately excluded from
/// `DayRecap.inputKey` — toggling it must not rewrite a recap's text.
struct RecapPreferences: Equatable, Sendable {
    var includeActionItems: Bool = true
    var length: DayRecapLength = .standard
    var privateNotifications: Bool = false

    static let standard = RecapPreferences()

    var isDefault: Bool { self == RecapPreferences.standard }
}

// MARK: - Day keys and occurrence attribution

/// Local-calendar day identity for recaps. Keys are `yyyy-MM-dd` in the
/// calendar's own time zone, so DST and midnight are handled by `Calendar`
/// rather than by string arithmetic.
enum DayRecapCalendar {
    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let year = parts.year ?? 0
        let month = parts.month ?? 0
        let day = parts.day ?? 0
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Start of the local day a key names, or nil for a malformed key.
    static func dayStart(forKey key: String, calendar: Calendar) -> Date? {
        let pieces = key.split(separator: "-")
        guard pieces.count == 3,
              let year = Int(pieces[0]),
              let month = Int(pieces[1]),
              let day = Int(pieces[2])
        else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        guard let noon = calendar.date(from: components) else { return nil }
        return calendar.startOfDay(for: noon)
    }

    /// The meeting's occurrence instant: when the conversation happened, not
    /// when it was transcribed. `createdAt` is that moment for every stored
    /// meeting, including an import whose date was corrected.
    static func occurrenceDate(of meeting: MeetingRecord) -> Date {
        meeting.createdAt
    }

    /// When one passage happened, when that is grounded. A stamped line is
    /// mapped through `MeetingRecord.occurrenceDate(forCapturedSeconds:)`, so
    /// pauses excluded from the captured timeline are added back as wall-clock
    /// elapsed time; an unstamped line has no better evidence than the
    /// session start, so it shares the meeting's own day.
    static func occurrenceDate(
        of segment: TranscriptSegment,
        in meeting: MeetingRecord
    ) -> Date {
        guard let start = segment.timing?.start, start.isFinite, start >= 0 else {
            return meeting.createdAt
        }
        return meeting.occurrenceDate(forCapturedSeconds: start)
    }

    static func dayKey(
        of segment: TranscriptSegment,
        in meeting: MeetingRecord,
        calendar: Calendar
    ) -> String {
        dayKey(for: occurrenceDate(of: segment, in: meeting), calendar: calendar)
    }
}

// MARK: - Stored recap

/// How much of one local day the recap actually covers. `isComplete` is only
/// true when every eligible meeting landed in the text and nothing is still
/// processing; a partial day keeps the numbers and `note` so the UI can say
/// "still processing N" instead of pretending the day is done.
struct DayRecapCoverage: Codable, Equatable, Sendable {
    /// Meetings whose occurrence touches this day, plus in-flight work the
    /// caller counted for it (a pending capture or queued job).
    var eligibleMeetingCount: Int = 0
    /// Meetings with usable transcript text that contributed to this recap.
    var includedMeetingCount: Int = 0
    /// Meetings/queued work that has not produced a transcript yet.
    var pendingMeetingCount: Int = 0
    /// The stored, deterministic explanation of a partial day; nil when
    /// complete.
    var note: String? = nil

    var isComplete: Bool {
        pendingMeetingCount == 0 && includedMeetingCount >= eligibleMeetingCount
    }
}

/// One persisted recap for one local day. Additive and decode-tolerant: every
/// field has a default, and the envelope stores it as an optional array, so a
/// library written before this type existed still decodes (and a library
/// written after it still opens in an older build that ignores the key).
struct DayRecap: Codable, Identifiable, Equatable, Sendable {
    /// `yyyy-MM-dd` in the calendar used when it was generated.
    var dayKey: String = ""
    var generatedAt: Date = Date(timeIntervalSinceReferenceDate: 0)
    /// Deterministic extractive text. Empty only when the day has eligible
    /// meetings but no usable transcript yet (see `coverage`).
    var text: String = ""
    /// Meetings whose occurrence touches the day, in occurrence order.
    var meetingIDs: [UUID] = []
    /// Transcript lines whose verbatim text appears in `text`, so a reader can
    /// audit exactly what the recap used.
    var coveredSegmentIDs: [String] = []
    var coverage: DayRecapCoverage = DayRecapCoverage()
    /// Identity of the exact inputs (day, preferences, language, revision and
    /// content hashes). Equal key ⇒ identical text, so `refresh` is idempotent.
    var inputKey: String = ""
    /// The prompt language actually used for labels: "english" or "chinese".
    var language: String = MeetingSummarizer.PromptLanguage.english.rawValue
    var length: String = DayRecapLength.standard.rawValue
    var includeActionItems: Bool = true

    var id: String { dayKey }

    var isPartial: Bool { !coverage.isComplete }

    var resolvedLanguage: MeetingSummarizer.PromptLanguage {
        MeetingSummarizer.PromptLanguage(rawValue: language) ?? .english
    }
}

// MARK: - Planner

/// Builds and refreshes the persisted recap for a day. Pure and synchronous.
enum DayRecapPlanner {
    /// How many days one automatic refresh pass may rebuild/backfill. Newest
    /// first. A library with older history still backfills the rest on demand:
    /// opening a day in Daily Recap forces that day (§`refreshDayRecap`). Bounds
    /// launch cost on a large imported library without dropping recent days.
    static let maximumAutomaticDays = 90

    /// Bound on stored recaps so a multi-year library cannot grow the envelope
    /// without limit. The newest days win; an older day is rebuilt on demand.
    static let maximumStoredRecaps = 366

    /// Bound on meeting blocks in one day's recap (a pathological import day).
    static let maximumMeetingBlocks = 24

    /// Shortest line worth showing as a key point when no stored key points
    /// exist yet. Filler ("Yeah.", "Okay.") never becomes a recap bullet.
    static let minimumKeyPointCharacters = 12

    /// Versioned, derived membership only. No transcript text is persisted.
    /// Version 2 also caches the meeting's `transcriptRevision`, so a warm
    /// refresh can reuse a cached transcript hash without re-hashing every
    /// pass; any correction/undo bumps the revision and forces exactly that
    /// meeting to be re-hashed and re-parsed. A v1 index is ignored once and
    /// rebuilt, so old stores remain correct.
    struct MembershipIndex: Codable, Equatable, Sendable {
        static let currentVersion = 2

        struct Entry: Codable, Equatable, Sendable {
            var start: Date
            var textHash: String
            /// The meeting's stored `transcriptRevision` when this entry was
            /// computed (nil for never-edited meetings). Optional so a v1
            /// index still decodes without throwing; v1 is ignored by version.
            var transcriptRevision: Int? = nil
            var dayKeys: [String]
        }

        var version = currentVersion
        var calendar: Calendar
        var entries: [String: Entry]
    }

    /// Result of one refresh pass. `didChange` is the persist signal: an
    /// unchanged pass must not rewrite the library.
    struct Refresh: Equatable, Sendable {
        var recaps: [DayRecap] = []
        var rebuiltDayKeys: [String] = []
        var removedDayKeys: [String] = []
        /// The storage bound dropped the oldest recaps this pass.
        var didTrim: Bool = false
        var membershipIndex: MembershipIndex?
        var parsedMembershipCount = 0
        var didChange: Bool { !rebuiltDayKeys.isEmpty || !removedDayKeys.isEmpty || didTrim }
    }

    // MARK: Day membership

    /// Every local day any stored meeting's occurrence touches, newest first.
    /// Keys come from `DayRecapCalendar`, so a day with only a cross-midnight
    /// passage (and no meeting started that day) is still included.
    static func dayKeys(in meetings: [MeetingRecord], calendar: Calendar) -> [String] {
        var keys = Set<String>()
        for meeting in meetings {
            keys.insert(DayRecapCalendar.dayKey(for: meeting.createdAt, calendar: calendar))
            for segment in meeting.segments {
                keys.insert(DayRecapCalendar.dayKey(of: segment, in: meeting, calendar: calendar))
            }
        }
        return keys.sorted(by: >)
    }

    /// Meetings whose occurrence touches `dayKey`, in occurrence order. This is
    /// the midnight rule the UI uses: a meeting started at 23:40 yesterday and
    /// running past midnight appears on both days, and its late passages are
    /// attributed to today.
    static func meetings(
        _ meetings: [MeetingRecord],
        on dayKey: String,
        calendar: Calendar,
        membershipIndex: MembershipIndex? = nil
    ) -> [MeetingRecord] {
        // Cheap membership read for the day UI: a valid index already records
        // every meeting's local day keys, so no transcript is parsed. Any
        // mismatch in version, calendar, IDs, start times or count falls back
        // to the authoritative scan rather than trusting a stale index.
        if let membershipIndex,
           membershipIndex.version == MembershipIndex.currentVersion,
           membershipIndex.calendar == calendar,
           membershipIndex.entries.count == meetings.count,
           meetings.allSatisfy({ meeting in
               guard let entry = membershipIndex.entries[meeting.id.uuidString] else { return false }
               return entry.start == meeting.createdAt
           }) {
            return meetings
                .filter { membershipIndex.entries[$0.id.uuidString]?.dayKeys.contains(dayKey) == true }
                .sorted {
                    if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                    return $0.id.uuidString < $1.id.uuidString
                }
        }
        return meetings
            .filter { meeting in
                DayRecapCalendar.dayKey(for: meeting.createdAt, calendar: calendar) == dayKey
                    || !segments(in: meeting, dayKey: dayKey, calendar: calendar).isEmpty
            }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.id.uuidString < $1.id.uuidString
            }
    }

    /// The passages of one meeting that actually happened on `dayKey`.
    static func segments(
        in meeting: MeetingRecord,
        dayKey: String,
        calendar: Calendar
    ) -> [TranscriptSegment] {
        meeting.segments.filter { segment in
            DayRecapCalendar.dayKey(of: segment, in: meeting, calendar: calendar) == dayKey
        }
    }

    // MARK: Compose

    /// Composes one recap from current evidence. Deterministic for a given
    /// day, meeting set, preferences and calendar.
    static func compose(
        dayKey: String,
        meetings: [MeetingRecord],
        preferences: RecapPreferences = .standard,
        languagePreference: SummaryLanguagePreference = .auto,
        calendar: Calendar,
        now: Date = Date(),
        additionalPendingCount: Int = 0
    ) -> DayRecap {
        let ordered = Array(self.meetings(meetings, on: dayKey, calendar: calendar).prefix(maximumMeetingBlocks))
        let inputKey = signature(
            dayKey: dayKey,
            meetings: ordered,
            preferences: preferences,
            languagePreference: languagePreference,
            additionalPendingCount: additionalPendingCount,
            calendar: calendar
        )
        return compose(
            dayKey: dayKey,
            ordered: ordered,
            inputKey: inputKey,
            preferences: preferences,
            languagePreference: languagePreference,
            calendar: calendar,
            now: now,
            additionalPendingCount: additionalPendingCount
        )
    }

    /// Membership and input identity have already been resolved by the caller.
    private static func compose(
        dayKey: String,
        ordered: [MeetingRecord],
        inputKey: String,
        preferences: RecapPreferences,
        languagePreference: SummaryLanguagePreference,
        calendar: Calendar,
        now: Date,
        additionalPendingCount: Int
    ) -> DayRecap {
        var blocks: [String] = []
        var covered: [String] = []
        var included = 0
        var pending = 0
        var dayText = ""

        for meeting in ordered {
            let daySegments = segments(in: meeting, dayKey: dayKey, calendar: calendar)
            let meetingText = daySegments.map(\.text).joined(separator: " ")
            dayText += " " + meetingText
            guard meeting.hasTranscriptText, !daySegments.isEmpty else {
                pending += 1
                continue
            }
            let language = languagePreference.resolved(
                fallback: MeetingSummarizer.promptLanguage(forText: meetingText)
            )
            let block = self.block(
                meeting: meeting,
                daySegments: daySegments,
                preferences: preferences,
                language: language,
                calendar: calendar
            )
            guard !block.lines.isEmpty else {
                pending += 1
                continue
            }
            included += 1
            blocks.append(block.lines.joined(separator: "\n"))
            covered.append(contentsOf: block.coveredSegmentIDs)
        }

        let resolved = languagePreference.resolved(
            fallback: MeetingSummarizer.promptLanguage(forText: dayText)
        )
        let text = clamped(blocks.joined(separator: "\n\n"), limit: preferences.length.characterLimit)

        let eligible = ordered.count + additionalPendingCount
        let pendingTotal = pending + additionalPendingCount
        let coverage = DayRecapCoverage(
            eligibleMeetingCount: eligible,
            includedMeetingCount: included,
            pendingMeetingCount: pendingTotal,
            note: coverageNote(
                eligible: eligible,
                included: included,
                pending: pendingTotal
            )
        )

        return DayRecap(
            dayKey: dayKey,
            generatedAt: now,
            text: text,
            meetingIDs: ordered.map(\.id),
            coveredSegmentIDs: Array(Set(covered)).sorted(),
            coverage: coverage,
            inputKey: inputKey,
            language: resolved.rawValue,
            length: preferences.length.rawValue,
            includeActionItems: preferences.includeActionItems
        )
    }

    /// One meeting's block: title, verbatim key points, explicit decisions and
    /// (when enabled) spotted commitments. Nothing is rephrased.
    private static func block(
        meeting: MeetingRecord,
        daySegments: [TranscriptSegment],
        preferences: RecapPreferences,
        language: MeetingSummarizer.PromptLanguage,
        calendar: Calendar
    ) -> (lines: [String], coveredSegmentIDs: [String]) {
        var lines: [String] = []
        var covered: [String] = []

        let title = singleLine(meeting.title)
        if !title.isEmpty { lines.append(title) }

        for point in keyPoints(
            meeting: meeting,
            daySegments: daySegments,
            limit: preferences.length.keyPointLimit
        ) {
            lines.append("• " + point.text)
            covered.append(contentsOf: point.segmentIDs)
        }

        let spotted = CommitmentSpotter.spot(
            in: daySegments,
            referenceDate: meeting.createdAt,
            calendar: calendar
        )
        let decisionLabel = language == .chinese ? "决定：" : "Decided:"
        for decision in spotted.filter({ $0.type == .decision })
            .prefix(preferences.length.decisionLimit) {
            lines.append("• " + decisionLabel + " " + decision.text)
            covered.append(decision.segment.id)
        }

        if preferences.includeActionItems {
            let actionLabel = language == .chinese ? "行动：" : "Action:"
            for action in spotted.filter({ $0.type == .action })
                .prefix(preferences.length.actionItemLimit) {
                let owner = groundedOwnerLabel(action)
                let suffix = owner.map { " (" + $0 + ")" } ?? ""
                lines.append("• " + actionLabel + " " + action.text + suffix)
                covered.append(action.segment.id)
            }
        }

        return (lines, covered)
    }

    /// Stored key points first (they are already verbatim, audited bullets).
    /// A meeting that has never been opened has none, so a deterministic,
    /// cheap, *spread-out* excerpt is used instead — never a fixed head
    /// window, and never a model call at launch.
    private static func keyPoints(
        meeting: MeetingRecord,
        daySegments: [TranscriptSegment],
        limit: Int
    ) -> [(text: String, segmentIDs: [String])] {
        guard limit > 0 else { return [] }
        let dayIDs = Set(daySegments.map(\.id))
        if let stored = meeting.keyPoints, !stored.isEmpty {
            // A stored bullet is used only when its first contributing line is
            // in this day, so a merged bullet can never import yesterday's text
            // into today's recap.
            let scoped = stored.filter { bullet in
                guard let anchor = bullet.segmentIDs.first else { return false }
                return dayIDs.contains(anchor)
            }
            if !scoped.isEmpty {
                return scoped.prefix(limit).map {
                    (text: $0.text, segmentIDs: $0.segmentIDs)
                }
            }
        }
        let candidates = daySegments.filter {
            $0.text.count >= minimumKeyPointCharacters
        }
        let pool = candidates.isEmpty ? daySegments : candidates
        guard !pool.isEmpty else { return [] }
        let picks = MeetingRecord.evenlySpacedLineIndices(count: pool.count, limit: limit)
        return picks.compactMap { index in
            guard index < pool.count, !pool[index].text.isEmpty else { return nil }
            return (text: pool[index].text, segmentIDs: [pool[index].id])
        }
    }

    /// Only a label the spotter itself grounded is shown. `.unknown` stays
    /// absent instead of inventing a person.
    private static func groundedOwnerLabel(_ commitment: SpottedCommitment) -> String? {
        guard commitment.owner.isGrounded else { return nil }
        let label = commitment.ownerLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let label, !label.isEmpty else { return nil }
        return label
    }

    // MARK: Identity

    /// Stable identity of the exact recap inputs. Process-independent (FNV-1a,
    /// not Swift's seeded `Hasher`), so the same library rebuilt on a new launch
    /// compares equal.
    static func signature(
        dayKey: String,
        meetings: [MeetingRecord],
        preferences: RecapPreferences,
        languagePreference: SummaryLanguagePreference,
        additionalPendingCount: Int,
        calendar: Calendar,
        textHashes: [String: MembershipIndex.Entry] = [:]
    ) -> String {
        var parts: [String] = [
            "day:\(dayKey)",
            "prefs:\(preferences.includeActionItems ? 1 : 0)/\(preferences.length.rawValue)",
            "lang:\(languagePreference.rawValue)",
            "pending:\(additionalPendingCount)",
            "calendar:\(calendar.identifier)/\(calendar.timeZone.identifier)"
        ]
        for meeting in meetings {
            // Hash the raw stored pass text, not re-parsed day segments: a text
            // change always changes the raw bytes, so this is an exact change
            // detector without re-parsing the transcript once per day. The
            // output language is a strict function of that text, so the
            // preference plus the text hash covers it.
            let textHash = textHashes[meeting.id.uuidString]?.textHash ?? transcriptHash(for: meeting)
            let keyPointIDs = (meeting.keyPoints ?? []).map(\.id).joined(separator: ",")
            parts.append(
                "\(meeting.id.uuidString)|\(meeting.createdAt.timeIntervalSinceReferenceDate)"
                    + "|\(meeting.title)|rev\(meeting.transcriptRevision ?? 0)"
                    + "|\(textHash)"
                    + "|kp\(stableHash(keyPointIDs))"
            )
        }
        return parts.joined(separator: "\n")
    }

    private static func transcriptHash(for meeting: MeetingRecord) -> String {
        stableHash(meeting.passes.map(\.text).joined(separator: "\n"))
    }

    /// Stable 64-bit FNV-1a over UTF-8; deterministic across processes.
    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    // MARK: Refresh

    /// Rebuilds only the days whose evidence or preferences changed, keeps
    /// every unchanged recap byte-for-byte (including `generatedAt`), and drops
    /// recaps whose day no longer has any meeting (deleted source).
    ///
    /// - Parameter pendingByDay: in-flight work the caller knows about, keyed
    ///   by local day key (a pending capture, a queued import). Added to that
    ///   day's pending count so the day is never labelled complete.
    static func refresh(
        existing: [DayRecap],
        meetings: [MeetingRecord],
        pendingByDay: [String: Int] = [:],
        preferences: RecapPreferences = .standard,
        languagePreference: SummaryLanguagePreference = .auto,
        calendar: Calendar,
        now: Date = Date(),
        maximumDays: Int = maximumAutomaticDays,
        membershipIndex: MembershipIndex? = nil,
        onlyDayKeys: Set<String>? = nil,
        isCancelled: () -> Bool = { false }
    ) -> Refresh {
        // Index membership once. Append in occurrence order so each day can
        // retain only its first maximumMeetingBlocks meetings, including
        // cross-midnight contributors. Retain no parsed transcript in the index.
        var meetingsByDay: [String: [MeetingRecord]] = [:]
        let cachedEntries: [String: MembershipIndex.Entry]
        if let membershipIndex, membershipIndex.version == MembershipIndex.currentVersion,
           membershipIndex.calendar == calendar {
            cachedEntries = membershipIndex.entries
        } else {
            cachedEntries = [:]
        }
        var entries: [String: MembershipIndex.Entry] = [:]
        var parsedMembershipCount = 0
        let chronological = meetings.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        for meeting in chronological {
            if isCancelled() { return Refresh(recaps: existing) }
            let id = meeting.id.uuidString
            let revision = meeting.transcriptRevision
            let entry: MembershipIndex.Entry
            if let stored = cachedEntries[id],
               stored.start == meeting.createdAt,
               stored.transcriptRevision == revision {
                // Revision unchanged: transcript text cannot have changed
                // (every accepted correction/undo increments it), so reuse
                // the cached hash and day keys without hashing or parsing.
                entry = stored
            } else {
                let textHash = transcriptHash(for: meeting)
                var days: Set<String> = [DayRecapCalendar.dayKey(for: meeting.createdAt, calendar: calendar)]
                for segment in meeting.segments {
                    days.insert(DayRecapCalendar.dayKey(of: segment, in: meeting, calendar: calendar))
                }
                parsedMembershipCount += 1
                entry = MembershipIndex.Entry(
                    start: meeting.createdAt,
                    textHash: textHash,
                    transcriptRevision: revision,
                    dayKeys: days.sorted()
                )
            }
            entries[id] = entry
            for day in entry.dayKeys where (meetingsByDay[day]?.count ?? 0) < maximumMeetingBlocks {
                meetingsByDay[day, default: []].append(meeting)
            }
        }
        let eligibleKeys: [String]
        if let onlyDayKeys {
            // Targeted refresh (text edits): rebuild only the requested days
            // that still have meetings; never touch unrelated recaps.
            eligibleKeys = onlyDayKeys.filter { meetingsByDay[$0] != nil }.sorted(by: >)
        } else {
            eligibleKeys = maximumDays > 0
                ? Array(meetingsByDay.keys.sorted(by: >).prefix(maximumDays))
                : []
        }

        var byKey: [String: DayRecap] = [:]
        for recap in existing { byKey[recap.dayKey] = recap }

        var rebuilt: [String] = []
        for key in eligibleKeys {
            if isCancelled() { return Refresh(recaps: existing) }
            let ordered = meetingsByDay[key] ?? []
            let extraPending = pendingByDay[key] ?? 0

            // Unchanged days skip composition and commitment detection.
            let cheapKey = signature(
                dayKey: key,
                meetings: ordered,
                preferences: preferences,
                languagePreference: languagePreference,
                additionalPendingCount: extraPending,
                calendar: calendar,
                textHashes: entries
            )
            if let stored = byKey[key], stored.inputKey == cheapKey {
                // Idempotent: same evidence, same text; keep the original
                // generatedAt and exact bytes.
                continue
            }

            let current = compose(
                dayKey: key,
                ordered: ordered,
                inputKey: cheapKey,
                preferences: preferences,
                languagePreference: languagePreference,
                calendar: calendar,
                now: now,
                additionalPendingCount: extraPending
            )
            byKey[key] = current
            rebuilt.append(key)
        }

        var removed: [String] = []
        let staleKeys: [String]
        if let onlyDayKeys {
            staleKeys = byKey.keys.filter { onlyDayKeys.contains($0) && meetingsByDay[$0] == nil }
        } else {
            staleKeys = byKey.keys.filter { meetingsByDay[$0] == nil }
        }
        for key in staleKeys {
            byKey.removeValue(forKey: key)
            removed.append(key)
        }

        let ordered = byKey.values.sorted { $0.dayKey > $1.dayKey }
        let bounded = ordered.count > maximumStoredRecaps
            ? Array(ordered.prefix(maximumStoredRecaps))
            : ordered
        return Refresh(
            recaps: bounded,
            rebuiltDayKeys: rebuilt.sorted(by: >),
            removedDayKeys: removed.sorted(by: >),
            didTrim: bounded.count < ordered.count,
            membershipIndex: MembershipIndex(calendar: calendar, entries: entries),
            parsedMembershipCount: parsedMembershipCount
        )
    }

    // MARK: Copy

    /// The honest coverage sentence. Nil only when the day is complete.
    static func coverageNote(eligible: Int, included: Int, pending: Int) -> String? {
        var parts: [String] = []
        if pending > 0 {
            parts.append(
                "Still processing \(pending) "
                    + (pending == 1 ? "meeting" : "meetings")
                    + " from this day. This recap is partial."
            )
        }
        if included < eligible {
            parts.append(
                "\(included) of \(eligible) meetings included."
            )
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: Text helpers

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Truncates on a line boundary so a clipped recap never ends mid-sentence
    /// with invented punctuation. A trailing ellipsis marks the clip.
    private static func clamped(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }
        var kept: [String] = []
        var total = 0
        for line in text.components(separatedBy: "\n") {
            let cost = line.count + (kept.isEmpty ? 0 : 1)
            if total + cost > max(0, limit - 1) { break }
            kept.append(line)
            total += cost
        }
        let joined = kept.joined(separator: "\n")
        return joined.isEmpty ? String(text.prefix(limit - 1)) + "…" : joined + "…"
    }
}
