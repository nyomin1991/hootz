import Foundation

// Deterministic, bilingual relative-date resolution for search (Gate 4, R1)
// plus the filter surface a search query can carry.
//
// Foundation only: no store, no model, no UI, no network. The same query,
// instant and calendar always produce the same expression, range and label,
// so the resolved filter can be shown to the user and checked on a host.
//
// Design boundaries (deliberate):
// - Resolve in the *user's* calendar and time zone. Day boundaries come from
//   `Calendar.startOfDay` and day/week/month arithmetic from `Calendar`, never
//   from `86400`-second offsets, so a DST day is still one day and a
//   spring-forward "today" is 23 hours long instead of swallowing an hour of
//   tomorrow.
// - Ranges are half-open: `start` is the first instant of the first day,
//   `end` is the first instant of the day after the last day. `contains` is a
//   plain instant comparison, which is exactly right across a DST change.
// - Interpreted, never guessed: a resolver returns either one expression it
//   actually found in the query or nothing. It never invents a range for a
//   query with no date words, and the label always shows the words it read.
// - Ambiguity is documented instead of hidden. A bare English weekday means
//   the most recent one at or before today ("what did I discuss Tuesday");
//   a bare Mandarin 周二/星期二 means that day inside the current calendar
//   week. Both are shown in the label, and the UI lets the user correct it.
// - Occurrence time, not processing time: search filters use when a meeting
//   or a passage *happened* (`createdAt` + recorded segment start), mirroring
//   `DayRecapCalendar.occurrenceDate`. This file repeats that tiny rule so it
//   stays host-compilable without the recap/model stack.

// MARK: - Date expression

enum SearchExpressionLanguage: String, Equatable, Sendable {
    case english
    case mandarin
}

/// What a matched phrase means, independent of when "now" is. Weekday values
/// use `Calendar`'s convention: 1 = Sunday … 7 = Saturday.
enum SearchDateKind: Equatable, Sendable {
    case today
    case yesterday
    case tomorrow
    case dayBeforeYesterday
    case dayAfterTomorrow
    case thisWeek
    case lastWeek
    case nextWeek
    case thisMonth
    case lastMonth
    case nextMonth
    /// The inclusive trailing window: today plus the previous `n - 1` days.
    case lastNDays(Int)
    /// The most recent occurrence of that weekday at or before today.
    case recentWeekday(Int)
    /// That weekday inside the current calendar week (may be in the future).
    case weekdayThisWeek(Int)
    case lastWeekday(Int)
    case nextWeekday(Int)
}

/// One interpreted relative-date phrase: the exact words read from the query,
/// what they mean, and which language they were written in.
struct DateExpression: Equatable, Sendable {
    /// The phrase exactly as it appeared in the query (original case/script).
    var matchedText: String
    var kind: SearchDateKind
    /// The phrase as the app refers to it in an interpreted-filter label
    /// ("last week", "上周", "last Tuesday"). Never a resolved date: the
    /// resolved dates are shown separately.
    var displayName: String
    var language: SearchExpressionLanguage
}

// MARK: - Date range

/// A resolved, half-open local-calendar range plus the label the UI shows so
/// the user can see (and correct) what their words were taken to mean.
struct SearchDateRange: Equatable, Sendable {
    /// First instant of the first day, inclusive.
    var start: Date
    /// First instant of the day after the last day, exclusive.
    var end: Date
    var expression: DateExpression
    /// "Mon 8 Dec – Sun 14 Dec", or "Tue 15 Dec" for a single day.
    var label: String

    /// Whether an occurrence instant falls inside the resolved range.
    func contains(_ date: Date) -> Bool {
        date >= start && date < end
    }

    /// The phrase alone, for a filter chip: "last week".
    var chipLabel: String { expression.displayName }

    /// The one-line interpreted filter the search header shows:
    /// "Looking at last week: Mon 8 Dec – Sun 14 Dec".
    var looksAtLabel: String { "Looking at \(expression.displayName): \(label)" }

    /// How many local days the range covers (DST-safe: uses date arithmetic).
    func dayCount(calendar: Calendar) -> Int {
        let days = calendar.dateComponents([.day], from: start, to: end).day ?? 1
        return max(1, days)
    }

    /// True when the range is exactly one local day, which is what makes a
    /// day-scoped chat session possible.
    func isSingleDay(calendar: Calendar) -> Bool {
        dayCount(calendar: calendar) == 1
    }

    /// `yyyy-MM-dd` of the first day, in the given calendar (same shape as
    /// `DayRecapCalendar.dayKey`).
    func startDayKey(calendar: Calendar) -> String {
        Self.dayKey(for: start, calendar: calendar)
    }

    /// `yyyy-MM-dd` of the last included day.
    func endDayKey(calendar: Calendar) -> String {
        let lastDay = calendar.date(byAdding: .day, value: -1, to: end) ?? start
        return Self.dayKey(for: lastDay, calendar: calendar)
    }

    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            parts.year ?? 0,
            parts.month ?? 0,
            parts.day ?? 0
        )
    }

    /// Short, content-free description for a chip or accessibility label.
    func accessibleDescription(calendar: Calendar) -> String {
        looksAtLabel
    }
}

/// One selectable correction for a wrong parse: the same range shape with the
/// words the menu shows ("Last week", "Yesterday").
struct SearchDatePreset: Identifiable, Equatable, Sendable {
    var title: String
    var range: SearchDateRange

    var id: String { "\(title)|\(range.start.timeIntervalSinceReferenceDate)" }
}

// MARK: - Resolver

enum SearchDateResolver {
    /// One resolution result: the expression found (if any), its range, and
    /// the query with the phrase removed so the date words do not compete
    /// with the user's keywords in ranking ("last week" must not make
    /// "week" a search term).
    struct Resolution: Equatable, Sendable {
        var expression: DateExpression? = nil
        var range: SearchDateRange? = nil
        /// The query with the matched phrase cut out, whitespace collapsed.
        var remainingQuery: String = ""
        var didFindExpression: Bool { expression != nil && range != nil }
    }

    // MARK: Resolve

    /// Finds at most one relative-date phrase in `query`, resolves it in
    /// `calendar`'s time zone, and returns the query without those words.
    /// Deterministic for the same query, `now` and `calendar`.
    static func resolve(
        query: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Resolution {
        guard let match = firstMatch(in: query) else {
            return Resolution(remainingQuery: collapse(query))
        }
        // Keep the words exactly as the user wrote them ("Last Tuesday"), not
        // the lowercase table entry, so the interpreted label quotes the query.
        var expression = match.pattern.expression
        expression.matchedText = String(query[match.range])
        let range = range(for: expression, now: now, calendar: calendar)
        return Resolution(
            expression: expression,
            range: range,
            remainingQuery: collapse(removing: match.range, from: query)
        )
    }

    /// Resolves one already-parsed expression.
    static func range(
        for expression: DateExpression,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> SearchDateRange {
        let today = calendar.startOfDay(for: now)

        func day(_ offset: Int) -> Date {
            calendar.date(byAdding: .day, value: offset, to: today) ?? today
        }
        func dayAfter(_ date: Date) -> Date {
            calendar.date(byAdding: .day, value: 1, to: date) ?? date
        }
        func weekStart(_ date: Date) -> Date {
            calendar.dateInterval(of: .weekOfYear, for: date)?.start
                ?? calendar.startOfDay(for: date)
        }
        func monthStart(_ date: Date) -> Date {
            calendar.dateInterval(of: .month, for: date)?.start
                ?? calendar.startOfDay(for: date)
        }

        var start = today
        var end = dayAfter(today)

        switch expression.kind {
        case .today:
            break
        case .yesterday:
            start = day(-1)
            end = today
        case .tomorrow:
            start = day(1)
            end = day(2)
        case .dayBeforeYesterday:
            start = day(-2)
            end = day(-1)
        case .dayAfterTomorrow:
            start = day(2)
            end = day(3)
        case .thisWeek:
            start = weekStart(today)
            end = calendar.date(byAdding: .weekOfYear, value: 1, to: start) ?? dayAfter(start)
        case .lastWeek:
            let current = weekStart(today)
            start = calendar.date(byAdding: .weekOfYear, value: -1, to: current) ?? current
            end = current
        case .nextWeek:
            let current = weekStart(today)
            start = calendar.date(byAdding: .weekOfYear, value: 1, to: current) ?? current
            end = calendar.date(byAdding: .weekOfYear, value: 2, to: current) ?? start
        case .thisMonth:
            start = monthStart(today)
            end = calendar.date(byAdding: .month, value: 1, to: start) ?? dayAfter(start)
        case .lastMonth:
            let current = monthStart(today)
            start = calendar.date(byAdding: .month, value: -1, to: current) ?? current
            end = current
        case .nextMonth:
            let current = monthStart(today)
            start = calendar.date(byAdding: .month, value: 1, to: current) ?? current
            end = calendar.date(byAdding: .month, value: 2, to: current) ?? start
        case .lastNDays(let requested):
            let count = max(1, requested)
            start = day(-(count - 1))
            end = day(1)
        case .recentWeekday(let weekday):
            let todayWeekday = calendar.component(.weekday, from: today)
            let delta = (todayWeekday - weekday + 7) % 7
            start = day(-delta)
            end = dayAfter(start)
        case .weekdayThisWeek(let weekday):
            let current = weekStart(today)
            let startWeekday = calendar.component(.weekday, from: current)
            let offset = (weekday - startWeekday + 7) % 7
            start = calendar.date(byAdding: .day, value: offset, to: current) ?? current
            end = dayAfter(start)
        case .lastWeekday(let weekday):
            let todayWeekday = calendar.component(.weekday, from: today)
            var delta = (todayWeekday - weekday + 7) % 7
            if delta == 0 { delta = 7 }
            start = day(-delta)
            end = dayAfter(start)
        case .nextWeekday(let weekday):
            let todayWeekday = calendar.component(.weekday, from: today)
            var delta = (weekday - todayWeekday + 7) % 7
            if delta == 0 { delta = 7 }
            start = day(delta)
            end = dayAfter(start)
        }

        return SearchDateRange(
            start: start,
            end: end,
            expression: expression,
            label: rangeLabel(start: start, end: end, calendar: calendar)
        )
    }

    /// The correction menu's fixed choices. Every range is built by the same
    /// resolver, so a corrected filter and a parsed one can never disagree.
    static func presets(now: Date = Date(), calendar: Calendar = .current) -> [SearchDatePreset] {
        let choices: [(String, SearchDateKind, String)] = [
            ("Today", .today, "today"),
            ("Yesterday", .yesterday, "yesterday"),
            ("Last 7 days", .lastNDays(7), "last 7 days"),
            ("This week", .thisWeek, "this week"),
            ("Last week", .lastWeek, "last week"),
            ("This month", .thisMonth, "this month"),
            ("Last month", .lastMonth, "last month")
        ]
        return choices.map { title, kind, spoken in
            let expression = DateExpression(
                matchedText: spoken,
                kind: kind,
                displayName: spoken,
                language: .english
            )
            return SearchDatePreset(
                title: title,
                range: range(for: expression, now: now, calendar: calendar)
            )
        }
    }

    // MARK: Labels

    /// "Tue 15 Dec" for one day, "Mon 8 Dec – Sun 14 Dec" for a span. English
    /// weekday/month abbreviations in the calendar's own time zone, so the
    /// label matches the phone's dates even when the UI language changes later.
    static func rangeLabel(start: Date, end: Date, calendar: Calendar) -> String {
        let days = max(1, calendar.dateComponents([.day], from: start, to: end).day ?? 1)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEE d MMM"
        if days == 1 { return formatter.string(from: start) }
        let lastDay = calendar.date(byAdding: .day, value: -1, to: end) ?? start
        return "\(formatter.string(from: start)) – \(formatter.string(from: lastDay))"
    }

    // MARK: Matching

    private struct Pattern {
        let expression: DateExpression
        let matchesOnWordBoundary: Bool
    }

    private struct Match {
        let pattern: Pattern
        let range: Range<String.Index>
    }

    /// Leftmost match wins; among matches starting at the same place the
    /// longest phrase wins ("last tuesday", not "tuesday"). That ordering is
    /// what keeps 上周二 from being read as 上周, and 上周 from being read as 周.
    private static func firstMatch(in query: String) -> Match? {
        var best: Match?
        for pattern in table {
            guard let range = matchRange(of: pattern, in: query) else { continue }
            if let current = best {
                if range.lowerBound > current.range.lowerBound { continue }
                if range.lowerBound == current.range.lowerBound,
                   query.distance(from: range.lowerBound, to: range.upperBound)
                    <= query.distance(from: current.range.lowerBound, to: current.range.upperBound) {
                    continue
                }
            }
            best = Match(pattern: pattern, range: range)
        }
        return best
    }

    private static func matchRange(of pattern: Pattern, in query: String) -> Range<String.Index>? {
        if pattern.matchesOnWordBoundary {
            var searchStart = query.startIndex
            while searchStart < query.endIndex,
                  let range = query.range(
                    of: pattern.expression.matchedText,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchStart..<query.endIndex
                  ) {
                if isWordBounded(range, in: query) { return range }
                searchStart = query.index(after: range.lowerBound)
            }
            return nil
        }
        return query.range(of: pattern.expression.matchedText)
    }

    /// Latin words must not match inside a longer Latin word ("week" inside
    /// "weekend", "mon" inside "monitor"). A Chinese neighbour is not a word
    /// separator failure: "上周" inside "上周二" is resolved by longest-match
    /// ordering, so only ASCII letters are treated as continuations.
    private static func isWordBounded(_ range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let previous = text[text.index(before: range.lowerBound)]
            if previous.isASCII, previous.isLetter { return false }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if next.isASCII, next.isLetter { return false }
        }
        return true
    }

    private static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cuts one matched phrase out and collapses the leftover whitespace, so
    /// "with Jen about Product X  last week ?" reads as the user's keywords.
    private static func collapse(removing range: Range<String.Index>, from text: String) -> String {
        var copy = text
        copy.replaceSubrange(range, with: " ")
        return collapse(copy)
    }

    // MARK: Phrase table

    /// The phrase table, built once. Every entry is an immutable value, so a
    /// shared static table is safe and keeps per-keystroke resolution cheap.
    private static let table: [Pattern] = buildPatterns()

    /// Ordered longest-first as a cheap first pass; `firstMatch` still applies
    /// the documented leftmost/longest rule.
    private static func buildPatterns() -> [Pattern] {
        var entries: [(text: String, kind: SearchDateKind, display: String, language: SearchExpressionLanguage)] = []

        // English weekdays. Long forms and the common three-letter forms; a
        // longer phrase always wins over a bare weekday (see firstMatch).
        let englishWeekdays: [(String, Int)] = [
            ("sunday", 1), ("monday", 2), ("tuesday", 3), ("wednesday", 4),
            ("thursday", 5), ("friday", 6), ("saturday", 7),
            ("sun", 1), ("mon", 2), ("tue", 3), ("tues", 3), ("wed", 4),
            ("thu", 5), ("thur", 5), ("thurs", 5), ("fri", 6), ("sat", 7)
        ]
        for (name, weekday) in englishWeekdays {
            entries.append(("last \(name)", .lastWeekday(weekday), "last \(name)", .english))
            entries.append(("next \(name)", .nextWeekday(weekday), "next \(name)", .english))
            entries.append(("this \(name)", .weekdayThisWeek(weekday), "this \(name)", .english))
            entries.append((name, .recentWeekday(weekday), name, .english))
        }

        entries.append(contentsOf: [
            ("day before yesterday", .dayBeforeYesterday, "day before yesterday", .english),
            ("day after tomorrow", .dayAfterTomorrow, "day after tomorrow", .english),
            ("today", .today, "today", .english),
            ("yesterday", .yesterday, "yesterday", .english),
            ("tomorrow", .tomorrow, "tomorrow", .english),
            ("last week", .lastWeek, "last week", .english),
            ("this week", .thisWeek, "this week", .english),
            ("next week", .nextWeek, "next week", .english),
            ("last month", .lastMonth, "last month", .english),
            ("this month", .thisMonth, "this month", .english),
            ("next month", .nextMonth, "next month", .english)
        ])

        // Mandarin days.
        entries.append(contentsOf: [
            ("今天", .today, "今天", .mandarin),
            ("今日", .today, "今日", .mandarin),
            ("昨天", .yesterday, "昨天", .mandarin),
            ("昨日", .yesterday, "昨日", .mandarin),
            ("明天", .tomorrow, "明天", .mandarin),
            ("明日", .tomorrow, "明日", .mandarin),
            ("前天", .dayBeforeYesterday, "前天", .mandarin),
            ("后天", .dayAfterTomorrow, "后天", .mandarin)
        ])

        // Mandarin weeks and months (both common spellings).
        entries.append(contentsOf: [
            ("上个星期", .lastWeek, "上个星期", .mandarin),
            ("上星期", .lastWeek, "上星期", .mandarin),
            ("上礼拜", .lastWeek, "上礼拜", .mandarin),
            ("上周", .lastWeek, "上周", .mandarin),
            ("这个星期", .thisWeek, "这个星期", .mandarin),
            ("这星期", .thisWeek, "这星期", .mandarin),
            ("本星期", .thisWeek, "本星期", .mandarin),
            ("本周", .thisWeek, "本周", .mandarin),
            ("这周", .thisWeek, "这周", .mandarin),
            ("下个星期", .nextWeek, "下个星期", .mandarin),
            ("下星期", .nextWeek, "下星期", .mandarin),
            ("下礼拜", .nextWeek, "下礼拜", .mandarin),
            ("下周", .nextWeek, "下周", .mandarin),
            ("上个月", .lastMonth, "上个月", .mandarin),
            ("上月", .lastMonth, "上月", .mandarin),
            ("这个月", .thisMonth, "这个月", .mandarin),
            ("这月", .thisMonth, "这月", .mandarin),
            ("本月", .thisMonth, "本月", .mandarin),
            ("下个月", .nextMonth, "下个月", .mandarin),
            ("下月", .nextMonth, "下月", .mandarin)
        ])

        // Mandarin weekdays: bare, this week, last week, next week.
        let mandarinWeekdays: [([String], Int)] = [
            (["星期日", "星期天", "周日", "周天"], 1),
            (["星期一", "周一"], 2),
            (["星期二", "周二"], 3),
            (["星期三", "周三"], 4),
            (["星期四", "周四"], 5),
            (["星期五", "周五"], 6),
            (["星期六", "周六"], 7)
        ]
        // Prefixes compose naturally: 上周二 / 上星期二 / 上个星期二 / 这周二 /
        // 本周二 / 下周二 / 下星期二. The week words 上周 / 本周 / 下周 also
        // exist on their own (table above); longest-match ordering keeps
        // 上周二 from being read as just 上周.
        for (names, weekday) in mandarinWeekdays {
            for name in names {
                entries.append((name, .weekdayThisWeek(weekday), name, .mandarin))
                for prefix in ["这", "本"] {
                    entries.append((prefix + name, .weekdayThisWeek(weekday), prefix + name, .mandarin))
                }
                for prefix in ["下", "下个"] {
                    entries.append((prefix + name, .nextWeekday(weekday), prefix + name, .mandarin))
                }
                for prefix in ["上", "上个"] {
                    entries.append((prefix + name, .lastWeekday(weekday), prefix + name, .mandarin))
                }
            }
        }

        // Longest first. Ties keep table order (weekday full names before
        // abbreviations), which is deterministic.
        return entries.enumerated()
            .sorted { left, right in
                if left.element.text.count != right.element.text.count {
                    return left.element.text.count > right.element.text.count
                }
                return left.offset < right.offset
            }
            .map { entry in
                Pattern(
                    expression: DateExpression(
                        matchedText: entry.element.text,
                        kind: entry.element.kind,
                        displayName: entry.element.display,
                        language: entry.element.language
                    ),
                    matchesOnWordBoundary: entry.element.language == .english
                )
            }
    }
}

// MARK: - Occurrence dates

/// When a meeting or one passage happened. Mirrors
/// `DayRecapCalendar.occurrenceDate`: `createdAt` is the conversation's moment,
/// and a stamped line is mapped through
/// `MeetingRecord.occurrenceDate(forCapturedSeconds:)`, the same pause-aware
/// conversion DayRecap uses. Captured transcript seconds exclude pauses, so a
/// privacy/interruption pause whose resume event carries a captured offset and
/// monotonic duration is added back as wall-clock elapsed time. Legacy pause
/// events without `capturedSeconds` are ignored by that method, so old rows
/// keep the original `createdAt + start` behaviour. An unstamped line has no
/// better evidence than the session start, so it shares the meeting's day.
enum SearchOccurrence {
    static func date(of meeting: MeetingRecord) -> Date {
        meeting.createdAt
    }

    static func date(of segment: TranscriptSegment, in meeting: MeetingRecord) -> Date {
        guard let start = segment.timing?.start, start.isFinite, start >= 0 else {
            return meeting.createdAt
        }
        return meeting.occurrenceDate(forCapturedSeconds: start)
    }

    /// Wall-clock end of one stamped passage, mapped through the same
    /// pause-aware conversion as its start. A line with only a start stamp
    /// ends at its start instant; an unstamped line ends at the meeting start.
    static func endDate(of segment: TranscriptSegment, in meeting: MeetingRecord) -> Date {
        guard let timing = segment.timing, timing.start.isFinite, timing.start >= 0 else {
            return meeting.createdAt
        }
        guard let end = timing.end, end.isFinite, end >= timing.start else {
            return date(of: segment, in: meeting)
        }
        return meeting.occurrenceDate(forCapturedSeconds: end)
    }

    /// Wall-clock duration of one passage (zero when untimed or single-stamp).
    static func duration(of segment: TranscriptSegment, in meeting: MeetingRecord) -> TimeInterval {
        max(0, endDate(of: segment, in: meeting).timeIntervalSince(date(of: segment, in: meeting)))
    }

    /// Wall-clock end of the whole captured meeting: the latest captured
    /// position across its timed segments, mapped through the same pause-aware
    /// conversion; `createdAt` when no line carries a timing.
    static func endDate(of meeting: MeetingRecord) -> Date {
        var latestCaptured: Double?
        for segment in meeting.segments {
            guard let timing = segment.timing, timing.start.isFinite, timing.start >= 0 else { continue }
            var position = timing.start
            if let end = timing.end, end.isFinite, end >= timing.start { position = end }
            latestCaptured = max(latestCaptured ?? position, position)
        }
        guard let latestCaptured else { return meeting.createdAt }
        return meeting.occurrenceDate(forCapturedSeconds: latestCaptured)
    }

    /// Wall-clock span of the meeting (zero for unstamped legacy rows).
    static func duration(of meeting: MeetingRecord) -> TimeInterval {
        max(0, endDate(of: meeting).timeIntervalSince(date(of: meeting)))
    }

    /// Whether any part of the meeting — its start, its pause-aware span, or
    /// any recorded passage (including a passage whose start/end straddles the
    /// range boundary) — overlaps the half-open range. A session that starts
    /// before the window and runs into it therefore still counts, and a
    /// session that starts inside but continues past the end is not dropped.
    static func meetingTouches(_ meeting: MeetingRecord, range: SearchDateRange) -> Bool {
        let start = date(of: meeting)
        if range.contains(start) { return true }
        let end = endDate(of: meeting)
        if end > start, start < range.end, end > range.start { return true }
        return meeting.segments.contains { segment in
            let segmentStart = date(of: segment, in: meeting)
            if range.contains(segmentStart) { return true }
            let segmentEnd = endDate(of: segment, in: meeting)
            return segmentEnd > segmentStart
                && segmentStart < range.end
                && segmentEnd > range.start
        }
    }

    static func segment(_ segment: TranscriptSegment, in meeting: MeetingRecord, isIn range: SearchDateRange) -> Bool {
        let start = date(of: segment, in: meeting)
        if range.contains(start) { return true }
        let end = endDate(of: segment, in: meeting)
        return end > start && start < range.end && end > range.start
    }
}

// MARK: - Search filters

/// Which sources a search may return. `.all` is the pre-filter behaviour.
enum SearchSourceFilter: String, Codable, CaseIterable, Identifiable, Equatable, Sendable {
    case all
    case meetings
    case notes

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "Everything"
        case .meetings: return "Meetings"
        case .notes: return "Notes"
        }
    }

    var includesMeetings: Bool { self != .notes }
    var includesNotes: Bool { self != .meetings }
}

/// The optional constraints one search carries. Empty is exactly the old
/// behaviour, so existing callers keep their ranking and results.
struct SearchFilters: Equatable, Sendable {
    /// Resolved occurrence-date window; nil means no date constraint.
    var dateRange: SearchDateRange? = nil
    var sources: SearchSourceFilter = .all
    /// Person names or aliases the result must involve. Matched against the
    /// meeting's stored person references, confirmed speaker names and
    /// transcript text (never inferred), widened through the personal
    /// vocabulary so an alias and its canonical spelling find each other.
    var people: [String] = []

    static let none = SearchFilters()

    var isEmpty: Bool {
        dateRange == nil && sources == .all && searchablePeople.isEmpty
    }

    var searchablePeople: [String] {
        people
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// The chips the search header shows for this filter set, in order:
    /// date first, then source, then people. Interpreted, so the user can
    /// see what was understood and correct it.
    var chipLabels: [String] {
        var labels: [String] = []
        if let dateRange { labels.append(dateRange.chipLabel) }
        if sources != .all { labels.append(sources.displayName) }
        if !searchablePeople.isEmpty { labels.append(searchablePeople.joined(separator: ", ")) }
        return labels
    }
}

// MARK: - People filter

/// Deterministic people matching for the search filter. Evidence only: a
/// person matches a meeting when the meeting stores that name on a person
/// reference, on a confirmed speaker label, or contains the name in its
/// transcript text. No name is inferred, and a mention is never treated as
/// attendance — the filter only asks whether the meeting involves the name.
enum SearchPeopleMatcher {
    /// Names with vocabulary variants, lowercased deduplicated. The canonical
    /// and every alias of one vocabulary group match each other.
    static func expandedNames(_ names: [String], vocabulary: [VocabularyEntry] = []) -> [String] {
        let equivalents = PersonalVocabulary.equivalents(from: vocabulary)
        var result: [String] = []
        var seen = Set<String>()
        for raw in names {
            guard let name = PersonalVocabulary.normalized(raw) else { continue }
            for spelling in [name] + (equivalents[name.lowercased()] ?? []) {
                let key = spelling.lowercased()
                guard seen.insert(key).inserted else { continue }
                result.append(spelling)
            }
        }
        return result
    }

    static func meetingMatches(
        _ meeting: MeetingRecord,
        names: [String],
        vocabulary: [VocabularyEntry] = []
    ) -> Bool {
        let expanded = expandedNames(names, vocabulary: vocabulary)
        guard !expanded.isEmpty else { return true }

        let references = (meeting.personReferences ?? []).map(\.displayName)
        let speakerNames = Array((meeting.speakerNames ?? [:]).values)
        let labelled = references + speakerNames
        if labelled.contains(where: { label in expanded.contains { matches(label, $0) } }) {
            return true
        }
        return meeting.segments.contains { segment in
            expanded.contains { matches(segment.text, $0) }
        }
    }

    static func noteMatches(
        _ note: NoteRecord,
        names: [String],
        meetings: [MeetingRecord],
        vocabulary: [VocabularyEntry] = []
    ) -> Bool {
        let expanded = expandedNames(names, vocabulary: vocabulary)
        guard !expanded.isEmpty else { return true }
        if expanded.contains(where: { matches(note.title, $0) || matches(note.body, $0) }) {
            return true
        }
        // A note linked to a matching meeting stays reachable: the note is
        // about that conversation even when the name is only in the transcript.
        let linked = Set(note.links.filter { $0.kind == .meeting }.map(\.id))
        guard !linked.isEmpty else { return false }
        return meetings.contains { meeting in
            linked.contains(meeting.id) && meetingMatches(meeting, names: names, vocabulary: vocabulary)
        }
    }

    /// Case-insensitive containment that respects Latin word boundaries and
    /// treats a Chinese name as a plain substring (Chinese has no spaces).
    static func matches(_ text: String, _ name: String) -> Bool {
        guard !text.isEmpty, !name.isEmpty else { return false }
        let isLatin = name.unicodeScalars.allSatisfy { $0.isASCII }
        guard isLatin else {
            return text.range(of: name, options: [.caseInsensitive]) != nil
        }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(
                of: name,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex
              ) {
            let beforeOK: Bool
            if range.lowerBound > text.startIndex {
                let previous = text[text.index(before: range.lowerBound)]
                beforeOK = !(previous.isASCII && previous.isLetter)
            } else {
                beforeOK = true
            }
            let afterOK: Bool
            if range.upperBound < text.endIndex {
                let next = text[range.upperBound]
                afterOK = !(next.isASCII && next.isLetter)
            } else {
                afterOK = true
            }
            if beforeOK && afterOK { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }
}
