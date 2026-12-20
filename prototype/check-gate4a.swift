import Foundation

// Standalone, Foundation-only regression harness for Gate 4 slice A:
// R1 (date-aware search) and R6 (persistent chat history).
//
// Covers:
//   R1 dates — English and Mandarin relative-date phrases resolve to the
//        expected half-open local-calendar range in the user's calendar,
//        including weekday phrases and a DST spring-forward/fall-back day;
//        an interpreted label is produced; a query with no date phrase
//        resolves nothing; date words are removed from the keyword query.
//   R1 filters — occurrence-date filtering (in-range passage in, out-of-range
//        passage out, cross-midnight sessions attributed by when they
//        happened), source-type filtering, people/alias filtering, and the
//        date-only browse that a "what did I discuss last week" query needs.
//   R1 facts — reviewable memory facts in search with provenance, distinct
//        from notes and recorded speech; rejected facts excluded; source,
//        date and people filters applied; snapshot/off-main retrieval carries
//        facts identically to direct retrieval.
//   R2 claims — claim-level answer validation against each cited quote,
//        abstention on missing/unsupported evidence, conflict and later-change
//        surfacing, and explicit abstention handling.
//   R6 — chat session/turn encode/decode (including tolerant decoding of a
//        partial or unknown-scope record), same-day follow-up continuity,
//        day-scoped sessions, follow-up context, content-free previews,
//        staleness on source deletion and on a corrected line, pruning
//        bounds, reopening older sessions and meeting/topic scopes through
//        the existing ChatHistory read APIs, and the prior-context Ask prompt.
//
// Foundation only. Compile on a Mac with Xcode 27:
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/DownstreamModels.swift prototype/MemorySearch.swift prototype/SearchDate.swift \
//     prototype/ChatHistory.swift prototype/ExtractiveSummarizer.swift \
//     prototype/check-gate4a.swift -o /tmp/hootz-check-gate4a
//   /tmp/hootz-check-gate4a
//
// MeetingHistoryView is included because `MeetingRecord` lives there;
// `ExtractiveSummarizer` because `MeetingRecord.keyPoints` uses
// `ExtractiveBullet`. Gate1Sections is deliberately not compiled (it imports
// SwiftUI/SQLite/Speech), which is why the chat envelope field is exercised
// through `[ChatSession]` JSON here and not through the private store types.

@main
struct CheckGate4A {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        // Singapore has no DST; Monday-first weeks match the founder's usage.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Singapore")!
        calendar.firstWeekday = 2

        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute
            ))!
        }

        /// Tue 15 December 2026, 14:00 SGT.
        let now = date(2026, 12, 15, 14)

        func meeting(
            _ id: String,
            title: String,
            at createdAt: Date,
            lines: [(Double?, String)]
        ) -> MeetingRecord {
            let text = lines.map { stamp, line in
                guard let stamp else { return line }
                return "[\(stamp)s] \(line)"
            }.joined(separator: "\n")
            return MeetingRecord(
                id: UUID(uuidString: id)!,
                title: title,
                createdAt: createdAt,
                passes: [MeetingTranscriptPass(locale: "en-US", seconds: 0, text: text)]
            )
        }

        // MARK: - R1: date expression → range (English)

        let releaseQuestion = "What did I discuss with Jen about Product X last week?"
        let lastWeek = SearchDateResolver.resolve(query: releaseQuestion, now: now, calendar: calendar)
        expect(lastWeek.expression?.displayName == "last week", "the release question should be read as last week")
        expect(lastWeek.expression?.matchedText == "last week", "the matched phrase is kept verbatim")
        expect(lastWeek.range?.start == date(2026, 12, 7), "last week starts on Monday 7 December")
        expect(lastWeek.range?.end == date(2026, 12, 14), "last week ends at the start of Monday 14 December")
        expect(lastWeek.range?.dayCount(calendar: calendar) == 7, "last week is seven days")
        expect(
            lastWeek.range?.label == "Mon 7 Dec – Sun 13 Dec",
            "the label names the real start and end days, got \(lastWeek.range?.label ?? "nil")"
        )
        expect(
            lastWeek.range?.looksAtLabel == "Looking at last week: Mon 7 Dec – Sun 13 Dec",
            "the interpreted filter sentence quotes the words and the dates"
        )
        expect(
            lastWeek.remainingQuery.contains("Product X")
                && !lastWeek.remainingQuery.lowercased().contains("last week"),
            "date words are removed from the keyword query"
        )
        expect(
            lastWeek.range?.contains(date(2026, 12, 8, 12)) == true,
            "a passage inside last week is in range"
        )
        expect(
            lastWeek.range?.contains(date(2026, 12, 14)) == false,
            "the range is half-open: the following Monday is not last week"
        )

        let yesterday = SearchDateResolver.resolve(query: "what did Jen say yesterday", now: now, calendar: calendar)
        expect(
            yesterday.range?.start == date(2026, 12, 14) && yesterday.range?.end == date(2026, 12, 15),
            "yesterday resolves to the previous local day"
        )
        expect(yesterday.range?.label == "Mon 14 Dec", "a one-day range names just that day")
        expect(yesterday.range?.isSingleDay(calendar: calendar) == true, "yesterday is a single-day range")

        let todayRange = SearchDateResolver.resolve(query: "today", now: now, calendar: calendar)
        expect(
            todayRange.range?.start == date(2026, 12, 15) && todayRange.range?.end == date(2026, 12, 16),
            "today resolves to the current local day"
        )

        let thisWeek = SearchDateResolver.resolve(query: "this week", now: now, calendar: calendar)
        expect(
            thisWeek.range?.start == date(2026, 12, 14) && thisWeek.range?.end == date(2026, 12, 21),
            "this week is the current Monday-based week"
        )
        expect(
            thisWeek.range?.start == lastWeek.range?.end,
            "this week starts exactly where last week ends"
        )

        let lastTuesday = SearchDateResolver.resolve(query: "what happened last Tuesday", now: now, calendar: calendar)
        expect(
            lastTuesday.range?.start == date(2026, 12, 8) && lastTuesday.range?.end == date(2026, 12, 9),
            "last Tuesday from a Tuesday means the previous week's Tuesday"
        )
        expect(lastTuesday.expression?.displayName == "last tuesday", "the weekday phrase keeps its words")

        let nextTuesday = SearchDateResolver.resolve(query: "next Tuesday", now: now, calendar: calendar)
        expect(nextTuesday.range?.start == date(2026, 12, 22), "next Tuesday is a week ahead, not today")

        let bareTuesday = SearchDateResolver.resolve(query: "Tuesday", now: now, calendar: calendar)
        expect(
            bareTuesday.range?.start == date(2026, 12, 15),
            "a bare English weekday means its most recent occurrence, today included"
        )

        let thisMonth = SearchDateResolver.resolve(query: "this month", now: now, calendar: calendar)
        expect(
            thisMonth.range?.start == date(2026, 12, 1) && thisMonth.range?.end == date(2027, 1, 1),
            "this month ends at the first day of next month"
        )
        let lastMonth = SearchDateResolver.resolve(query: "last month", now: now, calendar: calendar)
        expect(
            lastMonth.range?.start == date(2026, 11, 1) && lastMonth.range?.end == date(2026, 12, 1),
            "last month is the previous calendar month"
        )

        // No date phrase: no range, and the query is left alone.
        let noDate = SearchDateResolver.resolve(query: "Product X pricing", now: now, calendar: calendar)
        expect(noDate.expression == nil && noDate.range == nil, "a query without date words resolves nothing")
        expect(noDate.remainingQuery == "Product X pricing", "an untouched query keeps its words")

        // Latin date words must not match inside longer words.
        let falsePositive = SearchDateResolver.resolve(query: "monitor the weekend export", now: now, calendar: calendar)
        expect(falsePositive.range == nil, "date words inside longer Latin words are not a date expression")
        expect(
            SearchDateResolver.resolve(query: "last weekend", now: now, calendar: calendar).range == nil,
            "‘last weekend’ is not silently read as ‘last week’"
        )

        // MARK: - R1: date expression → range (Mandarin)

        let shangZhou = SearchDateResolver.resolve(query: "上周我们讨论的预算", now: now, calendar: calendar)
        expect(shangZhou.expression?.displayName == "上周", "上周 is recognised")
        expect(
            shangZhou.range?.start == date(2026, 12, 7) && shangZhou.range?.end == date(2026, 12, 14),
            "上周 resolves to the same Monday-based week as last week"
        )
        expect(shangZhou.remainingQuery == "我们讨论的预算", "the Mandarin date phrase is removed from the query")

        let shangZhouEr = SearchDateResolver.resolve(query: "上周二的会议讲了什么", now: now, calendar: calendar)
        expect(shangZhouEr.expression?.displayName == "上周二", "上周二 wins over the shorter 上周")
        expect(shangZhouEr.range?.start == date(2026, 12, 8), "上周二 is last week's Tuesday")

        let shangGeXingQiEr = SearchDateResolver.resolve(query: "上个星期二的决定", now: now, calendar: calendar)
        expect(shangGeXingQiEr.range?.start == date(2026, 12, 8), "上个星期二 is last week's Tuesday")

        let mingTian = SearchDateResolver.resolve(query: "明天的发布会", now: now, calendar: calendar)
        expect(
            mingTian.range?.start == date(2026, 12, 16) && mingTian.range?.end == date(2026, 12, 17),
            "明天 resolves to tomorrow"
        )

        let qianTian = SearchDateResolver.resolve(query: "前天的电话", now: now, calendar: calendar)
        expect(qianTian.range?.start == date(2026, 12, 13), "前天 resolves two days back")

        let shangGeYue = SearchDateResolver.resolve(query: "上个月的预算", now: now, calendar: calendar)
        expect(
            shangGeYue.range?.start == date(2026, 11, 1) && shangGeYue.range?.end == date(2026, 12, 1),
            "上个月 is the previous calendar month"
        )

        let zhouEr = SearchDateResolver.resolve(query: "周二的会议", now: now, calendar: calendar)
        expect(zhouEr.range?.start == date(2026, 12, 15), "a bare Mandarin weekday means that day this week")

        // MARK: - R1: DST safety

        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        pacific.firstWeekday = 2

        func pacificDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
            pacific.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }

        // US DST starts 02:00 on 8 March 2026 and ends 02:00 on 1 November 2026.
        let springNow = pacificDate(2026, 3, 8, 12)
        let springToday = SearchDateResolver.resolve(query: "today", now: springNow, calendar: pacific)
        expect(
            springToday.range?.start == pacificDate(2026, 3, 8)
                && springToday.range?.end == pacificDate(2026, 3, 9),
            "a spring-forward day still resolves to exactly one local day"
        )
        expect(
            springToday.range.map { Int($0.end.timeIntervalSince($0.start)) } == 23 * 3600,
            "the spring-forward local day is 23 real hours, proving day arithmetic, not 86400"
        )
        expect(
            springToday.range?.dayCount(calendar: pacific) == 1,
            "day count uses calendar arithmetic, so a 23-hour day counts as one day"
        )
        expect(
            springToday.range?.contains(pacificDate(2026, 3, 8, 23)) == true,
            "late on a spring-forward day is still inside today"
        )

        let springYesterday = SearchDateResolver.resolve(query: "yesterday", now: springNow, calendar: pacific)
        expect(
            springYesterday.range.map { Int($0.end.timeIntervalSince($0.start)) } == 24 * 3600,
            "the day before a spring-forward day is 24 hours"
        )

        let fallNow = pacificDate(2026, 11, 1, 12)
        let fallToday = SearchDateResolver.resolve(query: "today", now: fallNow, calendar: pacific)
        expect(
            fallToday.range.map { Int($0.end.timeIntervalSince($0.start)) } == 25 * 3600,
            "a fall-back local day is 25 real hours"
        )
        expect(
            fallToday.range?.dayCount(calendar: pacific) == 1,
            "a 25-hour day is still one calendar day"
        )

        // MARK: - R1: occurrence-date filtering

        // Created Tue 8 Dec 10:00: one unstamped line, one line 3600 s later.
        let planning = meeting(
            "00000000-0000-0000-0000-0000000000A1",
            title: "Product X planning",
            at: date(2026, 12, 8, 10),
            lines: [
                (nil, "Jen reviewed Product X"),
                (3600, "The export button stays out of the build")
            ]
        )
        let board = meeting(
            "00000000-0000-0000-0000-0000000000B2",
            title: "Board review",
            at: date(2026, 12, 2, 9),
            lines: [(nil, "Product X pricing was approved")]
        )
        // Starts Sun 13 Dec 23:40; the second line happens Mon 14 Dec 00:10.
        let overnight = meeting(
            "00000000-0000-0000-0000-0000000000C3",
            title: "Studio kickoff",
            at: date(2026, 12, 13, 23, 40),
            lines: [
                (0, "Kickoff at the studio"),
                (1800, "We decided to keep the API after midnight")
            ]
        )
        // Starts Sun 6 Dec 23:50; its one line happens Mon 7 Dec 00:10.
        let crossIn = meeting(
            "00000000-0000-0000-0000-0000000000D4",
            title: "Supplier review",
            at: date(2026, 12, 6, 23, 50),
            lines: [(1200, "Supplier samples arrive Monday")]
        )
        let apiNote = NoteRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E5")!,
            title: "API follow-up",
            body: "Ask design to remove the export button in the next build.",
            modifiedAt: date(2026, 12, 9, 9),
            links: []
        )

        let meetings = [planning, board, overnight, crossIn]
        let notes = [apiNote]
        let lastWeekRange = lastWeek.range
        let thisWeekRange = thisWeek.range
        guard let lastWeekRange, let thisWeekRange else {
            report(checks: checks, failures: failures)
            return
        }

        let lastWeekFilters = SearchFilters(dateRange: lastWeekRange, sources: .meetings)
        let thisWeekFilters = SearchFilters(dateRange: thisWeekRange, sources: .meetings)

        let lastWeekProduct = MemorySearch.hits(
            query: "Product X", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        expect(
            lastWeekProduct.contains { $0.source.id == planning.id }
                && !lastWeekProduct.contains { $0.source.id == board.id },
            "only the meeting whose passage happened last week is returned"
        )

        let unfilteredProduct = MemorySearch.hits(query: "Product X", meetings: meetings, notes: notes)
        expect(
            unfilteredProduct.contains { $0.source.id == planning.id }
                && unfilteredProduct.contains { $0.source.id == board.id },
            "the unfiltered query still finds both Product X meetings"
        )

        let lastWeekExport = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        expect(
            lastWeekExport.contains { $0.source.id == planning.id && $0.segmentID == "en-US:1" },
            "a passage inside the window is returned with its segment"
        )

        let thisWeekExport = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes, filters: thisWeekFilters
        )
        expect(
            thisWeekExport.isEmpty,
            "a meeting whose only matching passages are outside the window is not returned"
        )

        let thisWeekMidnight = MemorySearch.hits(
            query: "after midnight", meetings: meetings, notes: notes, filters: thisWeekFilters
        )
        expect(
            thisWeekMidnight.contains { $0.source.id == overnight.id },
            "a cross-midnight passage is attributed by when it happened"
        )
        let lastWeekMidnight = MemorySearch.hits(
            query: "after midnight", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        expect(
            lastWeekMidnight.isEmpty,
            "the same passage is not attributed to the previous week"
        )

        let lastWeekStudio = MemorySearch.hits(
            query: "studio", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        expect(
            lastWeekStudio.contains { $0.source.id == overnight.id },
            "the pre-midnight part of the same session belongs to last week"
        )

        let lastWeekSupplier = MemorySearch.hits(
            query: "supplier", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        expect(
            lastWeekSupplier.contains { $0.source.id == crossIn.id },
            "a session that starts before the window but speaks inside it is included"
        )

        let thisWeekSupplier = MemorySearch.hits(
            query: "supplier", meetings: meetings, notes: notes, filters: thisWeekFilters
        )
        expect(thisWeekSupplier.isEmpty, "that passage is not also claimed by this week")

        let outOfRangeTitle = MemorySearch.hits(
            query: "Board review", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        expect(
            !outOfRangeTitle.contains { $0.source.id == board.id },
            "a title-only match outside the window is not returned"
        )
        let titleOnly = MemorySearch.hits(query: "Board review", meetings: meetings, notes: notes)
        expect(
            titleOnly.contains { $0.source.id == board.id && $0.segmentID == nil },
            "without a filter the title-only record hit is unchanged"
        )

        // MARK: - R1: pause-aware occurrence (midnight across a privacy pause)

        let pauseMeetingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000C5")!
        var pauseMeeting = MeetingRecord(
            id: pauseMeetingID,
            title: "Late studio session",
            createdAt: date(2026, 12, 13, 23, 50),
            passes: [MeetingTranscriptPass(
                locale: "en-US",
                seconds: 0,
                text: "[300-600s] We resume at the venue.\n[900s] The budget is approved."
            )]
        )
        // Pause occurred at captured offset 300 s and lasted 900 s wall-clock:
        // captured 300 s → 00:10, captured 600 s → 00:15, captured 900 s → 00:20.
        pauseMeeting.captureGaps = [
            CaptureGapEvent(
                kind: .privacyResume,
                at: date(2026, 12, 14, 0, 10),
                seconds: 900,
                capturedSeconds: 300
            )
        ]
        expect(
            SearchOccurrence.date(of: pauseMeeting.segments[0], in: pauseMeeting) == date(2026, 12, 14, 0, 10)
                && SearchOccurrence.endDate(of: pauseMeeting.segments[0], in: pauseMeeting) == date(2026, 12, 14, 0, 15)
                && SearchOccurrence.duration(of: pauseMeeting.segments[0], in: pauseMeeting) == 300
                && SearchOccurrence.date(of: pauseMeeting.segments[1], in: pauseMeeting) == date(2026, 12, 14, 0, 20),
            "SearchOccurrence maps captured seconds through the pause-aware meeting conversion"
        )
        let noonOn14 = date(2026, 12, 14, 12)
        let day14 = SearchDateResolver.resolve(query: "today", now: noonOn14, calendar: calendar).range!
        let day13 = SearchDateResolver.resolve(query: "yesterday", now: noonOn14, calendar: calendar).range!
        let pauseDayHits = MemorySearch.hits(
            query: "venue",
            meetings: [pauseMeeting],
            notes: [],
            filters: SearchFilters(dateRange: day14, sources: .meetings)
        )
        expect(
            pauseDayHits.contains { $0.source.id == pauseMeetingID && $0.segmentID == "en-US:0" },
            "a passage pushed past midnight by a pause is attributed to the new day"
        )
        let pausePreviousHits = MemorySearch.hits(
            query: "venue",
            meetings: [pauseMeeting],
            notes: [],
            filters: SearchFilters(dateRange: day13, sources: .meetings)
        )
        expect(
            pausePreviousHits.isEmpty,
            "the same pause-shifted passage is not also attributed to the previous day"
        )
        expect(
            SearchOccurrence.meetingTouches(pauseMeeting, range: day14)
                && SearchOccurrence.duration(of: pauseMeeting) == 1800,
            "meeting overlap and duration use the pause-aware wall-clock span"
        )
        var legacyPause = pauseMeeting
        legacyPause.passes = [MeetingTranscriptPass(
            locale: "en-US",
            seconds: 0,
            text: "[300s] We meet at the old venue."
        )]
        // A legacy resume event has no captured offset: the pause is ignored
        // and old rows keep createdAt + start (23:50 + 300 s = 23:55).
        legacyPause.captureGaps = [
            CaptureGapEvent(kind: .privacyResume, at: date(2026, 12, 13, 23, 55), seconds: 900)
        ]
        expect(
            SearchOccurrence.date(of: legacyPause.segments[0], in: legacyPause) == date(2026, 12, 13, 23, 55),
            "a legacy pause event without a captured offset keeps createdAt + start"
        )

        // MARK: - R1: source filter

        let notesOnly = SearchFilters(dateRange: lastWeekRange, sources: .notes)
        let meetingsOnly = SearchFilters(dateRange: lastWeekRange, sources: .meetings)
        let allSources = SearchFilters(dateRange: lastWeekRange, sources: .all)

        let noteHits = MemorySearch.hits(query: "export button", meetings: meetings, notes: notes, filters: notesOnly)
        expect(
            noteHits.count == 1 && noteHits[0].source.id == apiNote.id,
            "the notes filter returns only the note"
        )
        let transcriptHits = MemorySearch.hits(query: "export button", meetings: meetings, notes: notes, filters: meetingsOnly)
        expect(
            transcriptHits.allSatisfy { $0.segmentID != nil } && !transcriptHits.isEmpty,
            "the meetings filter returns only transcript hits"
        )
        let bothHits = MemorySearch.hits(query: "export button", meetings: meetings, notes: notes, filters: allSources)
        expect(
            bothHits.contains { $0.source.id == apiNote.id }
                && bothHits.contains { $0.source.id == planning.id },
            "the all-sources filter keeps both kinds"
        )

        let noteOutOfRange = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(dateRange: thisWeekRange, sources: .notes)
        )
        expect(
            noteOutOfRange.isEmpty,
            "a note edited outside the window is excluded by its own date"
        )

        // MARK: - R1: people filter

        let jennifer = meeting(
            "00000000-0000-0000-0000-0000000000F6",
            title: "Design sign-off",
            at: date(2026, 12, 9, 15),
            lines: [(nil, "Jennifer signed off on Product X")]
        )
        let mandarin = meeting(
            "00000000-0000-0000-0000-0000000000A7",
            title: "预算评审",
            at: date(2026, 12, 10, 11),
            lines: [(nil, "小明的预算已经批准")]
        )
        let peopleLibrary = meetings + [jennifer, mandarin]

        let jenProduct = MemorySearch.hits(
            query: "Product X",
            meetings: peopleLibrary,
            notes: notes,
            filters: SearchFilters(people: ["Jen"])
        )
        expect(
            Set(jenProduct.map(\.source.id)) == [planning.id],
            "the people filter keeps only meetings that involve Jen"
        )

        let aliasVocabulary = [VocabularyEntry(alias: "Jen", canonical: "Jennifer")]
        let aliasProduct = MemorySearch.hits(
            query: "Product X",
            meetings: peopleLibrary,
            notes: notes,
            vocabulary: aliasVocabulary,
            filters: SearchFilters(people: ["Jen"])
        )
        expect(
            Set(aliasProduct.map(\.source.id)) == [planning.id, jennifer.id],
            "a personal-vocabulary alias widens the people filter"
        )

        let plainJennifer = MemorySearch.hits(
            query: "Product X",
            meetings: peopleLibrary,
            notes: notes,
            filters: SearchFilters(people: ["Jennifer"])
        )
        expect(
            Set(plainJennifer.map(\.source.id)) == [jennifer.id],
            "without the alias, ‘Jennifer’ does not partially match ‘Jen’"
        )

        let mandarinPeople = MemorySearch.hits(
            query: "",
            meetings: peopleLibrary,
            notes: notes,
            filters: SearchFilters(people: ["小明"])
        )
        expect(
            mandarinPeople.contains { $0.source.id == mandarin.id },
            "a Mandarin name filter is a substring match"
        )
        expect(
            !mandarinPeople.contains { $0.source.id == planning.id },
            "a Mandarin name does not match unrelated meetings"
        )

        let combined = MemorySearch.hits(
            query: "Product X",
            meetings: peopleLibrary,
            notes: notes,
            filters: SearchFilters(dateRange: lastWeekRange, people: ["Jen"])
        )
        expect(
            Set(combined.map(\.source.id)) == [planning.id],
            "date and people filters combine"
        )

        // MARK: - R1: date-only browse and chips

        let pureDate = SearchDateResolver.resolve(query: "last week", now: now, calendar: calendar)
        expect(pureDate.remainingQuery.isEmpty, "a query that is only a date leaves no keywords")
        let browse = MemorySearch.browsing(
            meetings: meetings,
            notes: notes,
            filters: SearchFilters(dateRange: lastWeekRange, sources: .meetings)
        )
        expect(
            Set(browse.map(\.source.id)) == [planning.id, overnight.id, crossIn.id],
            "a date-only query lists the records that occurred in the window"
        )
        expect(
            browse.first?.source.id == overnight.id,
            "the browse is newest first"
        )
        let keywordless = SearchDateResolver.resolve(
            query: "what did I discuss last week", now: now, calendar: calendar
        )
        expect(
            !keywordless.remainingQuery.lowercased().contains("last week")
                && keywordless.remainingQuery.contains("discuss"),
            "the date phrase is removed and the user's own words are kept"
        )
        expect(
            MemorySearch.hits(
                query: keywordless.remainingQuery,
                meetings: meetings,
                notes: notes,
                filters: SearchFilters(dateRange: lastWeekRange, sources: .meetings)
            ).isEmpty,
            "keywords that match nothing in the window fall back to the browse list in the UI"
        )

        let filters = SearchFilters(dateRange: lastWeekRange, sources: .meetings, people: ["Jen"])
        expect(
            filters.chipLabels == ["last week", "Meetings", "Jen"],
            "the interpreted chips name the date, source and people, got \(filters.chipLabels)"
        )
        expect(SearchFilters.none.isEmpty, "an empty filter set is the old behaviour")
        expect(!filters.isEmpty, "an active filter set is not empty")

        let presets = SearchDateResolver.presets(now: now, calendar: calendar)
        expect(presets.count == 7, "the correction menu offers seven fixed ranges")
        expect(
            presets.first { $0.title == "Last week" }?.range.start == date(2026, 12, 7),
            "a preset range is built by the same resolver as a parsed one"
        )
        let lastSeven = presets.first { $0.title == "Last 7 days" }?.range
        expect(
            lastSeven?.start == date(2026, 12, 9) && lastSeven?.end == date(2026, 12, 16),
            "last 7 days includes today and the six before it"
        )
        expect(
            lastSeven?.contains(date(2026, 12, 15, 23, 59)) == true,
            "a trailing window includes the rest of today"
        )

        // MARK: - R6: chat session and turn persistence

        let citation = ChatCitation(
            kind: .meeting,
            sourceID: planning.id,
            segmentID: "en-US:1",
            title: planning.title,
            quotedText: "The export button stays out of the build"
        )
        let firstTurn = ChatHistory.turn(
            question: "What did we decide about the export button?",
            answer: "It stays out of the build.",
            citations: [citation],
            at: date(2026, 12, 9, 10)
        )
        let scope = ChatScope.day("2026-12-09")
        let recorded = ChatHistory.appending(
            firstTurn, to: [], scope: scope, now: date(2026, 12, 9, 10), calendar: calendar
        )
        expect(recorded.sessions.count == 1, "the first answer starts one session")
        expect(recorded.sessionID == recorded.sessions[0].id, "the returned id is the stored session")
        expect(recorded.sessions[0].scope == scope, "the session keeps its day scope")
        expect(recorded.sessions[0].title == "Chat · 2026-12-09", "a day session has a content-free title")
        expect(recorded.sessions[0].turns.count == 1, "the turn is stored once")

        let followUpTurn = ChatHistory.turn(
            question: "And the API?",
            answer: "It is kept.",
            citations: [],
            at: date(2026, 12, 9, 10, 5)
        )
        let continued = ChatHistory.appending(
            followUpTurn,
            to: recorded.sessions,
            scope: scope,
            now: date(2026, 12, 9, 10, 5),
            calendar: calendar
        )
        expect(
            continued.sessions.count == 1
                && continued.sessionID == recorded.sessionID
                && continued.sessions[0].turns.count == 2,
            "a same-day follow-up continues the same session"
        )
        expect(
            ChatHistory.followUpContext(for: continued.sessions[0])?.contains("Q: What did we decide") == true,
            "the follow-up context carries the earlier question"
        )
        expect(
            ChatHistory.followUpContext(for: continued.sessions[0])?.contains("A: It stays out of the build.") == true,
            "the follow-up context carries the earlier answer"
        )

        let nextDay = ChatHistory.appending(
            ChatHistory.turn(question: "Anything new?", answer: "No.", at: date(2026, 12, 10, 9)),
            to: continued.sessions,
            scope: scope,
            now: date(2026, 12, 10, 9),
            calendar: calendar
        )
        expect(
            nextDay.sessions.count == 2 && nextDay.sessionID != recorded.sessionID,
            "a new local day starts a new session instead of absorbing it"
        )

        let otherScope = ChatHistory.appending(
            ChatHistory.turn(question: "Budget?", answer: "Approved.", at: date(2026, 12, 10, 9, 5)),
            to: nextDay.sessions,
            scope: .topic("Budget"),
            now: date(2026, 12, 10, 9, 5),
            calendar: calendar
        )
        expect(otherScope.sessions.count == 3, "a different scope is a different session")
        expect(
            ChatHistory.currentSession(for: .topic("budget"), in: otherScope.sessions)?.id == otherScope.sessionID,
            "the topic scope is matched case-insensitively"
        )

        let abstainedSession = ChatHistory.appending(
            ChatHistory.turn(
                question: "What did we decide about pricing?",
                answer: "Insufficient evidence",
                abstained: true,
                at: date(2026, 12, 11, 9)
            ),
            to: [],
            scope: .library,
            now: date(2026, 12, 11, 9),
            calendar: calendar
        )
        expect(
            ChatHistory.followUpContext(for: abstainedSession.sessions[0]) == nil,
            "an abstained answer is never carried into a follow-up"
        )
        expect(ChatHistory.followUpContext(for: nil) == nil, "no session means no prior context")

        // MARK: - R6: encode / decode

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        let encoded = try? encoder.encode(continued.sessions)
        let decoded = encoded.flatMap { try? decoder.decode([ChatSession].self, from: $0) }
        expect(decoded == continued.sessions, "a session list round-trips exactly, citations included")

        let encodedJSON = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        expect(
            encodedJSON.contains("chat") || encodedJSON.contains("scope"),
            "the stored shape names its scope and turns"
        )
        expect(
            encodedJSON.contains("quotedText"),
            "a citation stores the verbatim text it quoted"
        )

        // Tolerant decoding: every missing field falls back, unknown scope kind
        // reads as the whole-library scope rather than failing the envelope.
        let partial = Data(#"[{"turns":[{"question":"hi"}]}]"#.utf8)
        let lenient = try? decoder.decode([ChatSession].self, from: partial)
        expect(lenient?.count == 1, "a partial session still decodes")
        expect(lenient?[0].scope == .library, "a missing scope falls back to library")
        expect(lenient?[0].turns.first?.question == "hi", "a partial turn keeps its question")
        expect(lenient?[0].turns.first?.citations.isEmpty == true, "a missing citation list is empty, not fatal")
        expect(lenient?[0].turns.first?.stale == false, "a missing stale flag reads as not stale")

        let unknownScope = Data(#"{"kind":"chapter","dayKey":"2026-12-09"}"#.utf8)
        let decodedScope = try? decoder.decode(ChatScope.self, from: unknownScope)
        expect(decodedScope == .library, "an unknown scope kind decodes as library, tolerant of later builds")

        let roundTripScope = try? decoder.decode(ChatScope.self, from: encoder.encode(ChatScope.day("2026-12-09")))
        expect(roundTripScope == .day("2026-12-09"), "a day scope round-trips")

        // MARK: - R6: staleness on deletion and correction

        let storedSession = continued.sessions.first { $0.id == continued.sessionID }!
        let storedTurn = storedSession.turns.first { !$0.citations.isEmpty }!
        expect(
            !storedTurn.isStale(in: [planning], notes: notes),
            "an unchanged source keeps the answer current"
        )

        let afterDeletion = ChatHistory.markingDeletedSource(
            MemoryLink(kind: .meeting, id: planning.id),
            in: continued.sessions
        )
        let deletedTurn = afterDeletion.flatMap(\.turns).first { $0.id == storedTurn.id }
        expect(deletedTurn?.stale == true, "deleting a cited source marks the turn stale")
        expect(deletedTurn?.staleReason == .sourceDeleted, "the reason is recorded")
        expect(
            deletedTurn?.isStale(in: [board], notes: notes) == true,
            "a stale answer stays visibly stale even after the source is gone"
        )
        expect(
            deletedTurn?.citations.contains { $0.sourceExists(in: [board], notes: notes) } == false,
            "the deleted citation no longer resolves to a source"
        )

        var edited = planning
        edited.passes = [MeetingTranscriptPass(
            locale: "en-US",
            seconds: 0,
            text: "[0s] Jen reviewed Product X\n[3600s] The export button returns in the next build"
        )]
        expect(
            storedTurn.isStale(in: [edited], notes: notes) == true,
            "a corrected cited line makes the stored answer stale at read time"
        )
        let afterChange = ChatHistory.markingChangedSegment("en-US:1", in: continued.sessions)
        let changedTurn = afterChange.flatMap(\.turns).first { $0.id == storedTurn.id }
        expect(changedTurn?.staleReason == .sourceChanged, "a correction is persisted with its own reason")
        expect(
            changedTurn?.answer == storedTurn.answer,
            "marking a turn stale never rewrites the answer text"
        )
        let unrelatedChange = ChatHistory.markingChangedSegment("en-US:0", in: continued.sessions)
        expect(
            unrelatedChange.flatMap(\.turns).first { $0.id == storedTurn.id }?.stale == false,
            "an unrelated line change does not mark the turn"
        )

        // MARK: - R6: privacy, deletion and bounds

        let preview = ChatHistory.preview(for: storedSession)
        expect(preview.turnCount == 2, "the preview counts the turns")
        expect(
            !preview.lockScreenText.contains("export")
                && !preview.lockScreenText.lowercased().contains("jen")
                && !preview.lockScreenText.contains("decide"),
            "a locked-screen preview never contains a question, answer or name"
        )
        expect(
            preview.lockScreenText.contains("questions"),
            "the preview says how many questions, got \(preview.lockScreenText)"
        )

        let removed = ChatHistory.deleting(recorded.sessionID, from: continued.sessions)
        expect(removed.count == continued.sessions.count - 1, "deleting a session removes it")
        expect(!removed.contains { $0.id == recorded.sessionID }, "the deleted session is gone")

        var manySessions: [ChatSession] = []
        for index in 0..<70 {
            manySessions.append(ChatSession(
                scope: .topic("topic\(index)"),
                createdAt: date(2026, 11, 1),
                updatedAt: date(2026, 11, 1).addingTimeInterval(Double(index) * 60),
                turns: [ChatTurn(question: "q\(index)", answer: "a\(index)", createdAt: date(2026, 11, 1))]
            ))
        }
        let pruned = ChatHistory.pruning(manySessions)
        expect(pruned.count == ChatHistory.maximumSessions, "session storage is bounded")
        expect(
            (pruned.first?.updatedAt ?? .distantPast) > (pruned.last?.updatedAt ?? .distantFuture),
            "pruning keeps the newest sessions, newest first"
        )
        var longSession = ChatSession(scope: .library, createdAt: date(2026, 12, 1))
        longSession.turns = (0..<45).map {
            ChatTurn(question: "q\($0)", answer: "a\($0)", createdAt: date(2026, 12, 1))
        }
        let longPruned = ChatHistory.pruning([longSession])
        expect(
            longPruned.first?.turns.count == ChatHistory.maximumTurnsPerSession,
            "turns per session are bounded"
        )
        expect(
            longPruned.first?.turns.last?.question == "q44",
            "the newest turns survive pruning"
        )

        var fatSession = ChatSession(scope: .library, createdAt: date(2026, 12, 1))
        fatSession.turns = (0..<10).map { index in
            ChatTurn(
                question: String(repeating: "x", count: 1_900) + "\(index)",
                answer: String(repeating: "y", count: 1_900),
                createdAt: date(2026, 12, 1)
            )
        }
        let fatPruned = ChatHistory.pruning([fatSession])
        let fatCost = fatPruned.first?.turns.reduce(0) { $0 + ChatHistory.turnCharacterCost($1) } ?? 0
        expect(
            fatPruned.first?.turns.count ?? 0 < 10,
            "a session of very long answers is trimmed by the character budget"
        )
        expect(
            fatCost <= ChatHistory.maximumCharactersPerSession,
            "a pruned session stays inside its character budget"
        )
        expect(
            fatPruned.first?.turns.last?.question.hasSuffix("9") == true,
            "the character budget also keeps the newest turn"
        )

        // MARK: - R6: Ask prompt carries context, not evidence

        let exportHits = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes, filters: lastWeekFilters
        )
        let evidence = MemorySearch.evidence(from: exportHits, meetings: meetings)
        expect(!evidence.isEmpty, "the citation prompt has real evidence")
        let plainPrompt = MemorySearch.askPrompt(question: "And the API?", evidence: evidence)
        let contextPrompt = MemorySearch.askPrompt(
            question: "And the API?",
            evidence: evidence,
            priorContext: "Q: What did we decide about the export button?\nA: It stays out of the build."
        )
        expect(
            contextPrompt.contains("Earlier in this conversation"),
            "a follow-up prompt carries the earlier conversation"
        )
        expect(
            contextPrompt.contains("not evidence"),
            "the prompt tells the model the prior conversation is not evidence"
        )
        expect(
            contextPrompt.components(separatedBy: "[1]").count
                == plainPrompt.components(separatedBy: "[1]").count,
            "prior context is never numbered as evidence"
        )
        expect(
            plainPrompt == MemorySearch.askPrompt(question: "And the API?", evidence: evidence, priorContext: nil),
            "a first question keeps the previous prompt exactly"
        )

        // MARK: - R1: reviewable memory facts in search

        func makeFact(
            _ id: String,
            _ text: String,
            category: MemoryFactCategory = .interesting,
            state: MemoryFactReviewState = .confirmed,
            source: MemoryFactSource?,
            evidence: String? = nil,
            at updatedAt: Date? = nil
        ) -> MemoryFact {
            let stamp = updatedAt ?? date(2026, 12, 9, 12)
            return MemoryFact(
                id: UUID(uuidString: id)!,
                category: category,
                text: text,
                source: source,
                state: state,
                createdAt: stamp,
                updatedAt: stamp,
                evidence: evidence
            )
        }

        let confirmedFact = makeFact(
            "00000000-0000-0000-0000-000000000F01",
            "Keeps the API and removes the export button",
            source: .meeting(planning.id, segmentID: "en-US:1"),
            evidence: "export button stays out of the build"
        )
        let suggestedFact = makeFact(
            "00000000-0000-0000-0000-000000000F02",
            "Prefers written follow-ups after Product X reviews",
            state: .suggested,
            source: .meeting(planning.id, segmentID: "en-US:0"),
            evidence: "reviewed Product X"
        )
        let rejectedFact = makeFact(
            "00000000-0000-0000-0000-000000000F03",
            "Rejected claim about the export button",
            state: .rejected,
            source: .meeting(planning.id, segmentID: "en-US:1"),
            evidence: "export button stays out of the build"
        )
        let manualFact = makeFact(
            "00000000-0000-0000-0000-000000000F04",
            "Founder handles supplier pricing directly",
            category: .manual,
            source: nil
        )
        let noteFact = makeFact(
            "00000000-0000-0000-0000-000000000F05",
            "Design prefers the export button note",
            source: .note(apiNote.id),
            evidence: "remove the export button"
        )
        let staleFact = makeFact(
            "00000000-0000-0000-0000-000000000F06",
            "Keep the API confirmed stale",
            source: .meeting(planning.id, segmentID: "en-US:0"),
            evidence: "this span is no longer in the cited line"
        )
        let facts = [confirmedFact, suggestedFact, rejectedFact, manualFact, noteFact, staleFact]

        let factHits = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes, facts: facts
        )
        let confirmedHit = factHits.first { $0.fact?.id == confirmedFact.id }
        expect(
            confirmedHit?.kind == .fact && confirmedHit?.isFact == true && confirmedHit?.isTranscript == false,
            "a reviewable memory fact is returned as an explicit fact hit"
        )
        expect(
            confirmedHit?.fact?.state == .confirmed
                && confirmedHit?.fact?.category == .interesting
                && confirmedHit?.fact?.provenance == MemoryFactSource.meeting(planning.id, segmentID: "en-US:1")
                && confirmedHit?.fact?.evidence == "export button stays out of the build"
                && confirmedHit?.fact?.sourceTitle == planning.title
                && confirmedHit?.fact?.provenanceIsCurrent == true,
            "a fact hit keeps its review state, exact segment provenance and quoted span"
        )
        expect(
            confirmedHit?.source == MemoryLink(kind: .meeting, id: planning.id)
                && confirmedHit?.segmentID == "en-US:1"
                && confirmedHit?.title == planning.title
                && confirmedHit?.locale == nil
                && confirmedHit?.text.contains("export button") == true
                && confirmedHit?.id.hasPrefix("fact:") == true,
            "a fact hit mirrors its source record, stable segment and fact identity"
        )
        expect(
            factHits.contains { $0.fact?.id == confirmedFact.id }
                && factHits.contains { $0.kind == .transcript && $0.segmentID == "en-US:1" }
                && factHits.contains { $0.kind == .note && $0.source.id == apiNote.id },
            "search returns transcripts, notes and memories side by side"
        )
        expect(
            !factHits.contains { $0.fact?.id == rejectedFact.id },
            "rejected memory facts are never returned in search"
        )
        let noteFactHit = factHits.first { $0.fact?.id == noteFact.id }
        expect(
            noteFactHit?.kind == .fact
                && noteFactHit?.fact?.provenance == MemoryFactSource.note(apiNote.id)
                && noteFactHit?.fact?.sourceTitle == apiNote.title
                && noteFactHit?.fact?.provenanceIsCurrent == true
                && noteFactHit?.isNote == false,
            "a note-sourced fact stays a fact with note provenance, not a note"
        )
        let staleFactHit = MemorySearch.hits(
            query: "confirmed stale", meetings: meetings, notes: notes, facts: facts
        ).first { $0.fact?.id == staleFact.id }
        expect(
            staleFactHit?.fact?.provenanceIsCurrent == false,
            "a fact whose quoted span no longer matches its line is flagged stale"
        )
        expect(
            factHits.filter { $0.kind == .fact }.allSatisfy { !MemorySearch.isTranscriptHit($0) }
                && MemorySearch.evidence(
                    from: factHits.filter { $0.kind == .fact }, meetings: meetings
                ).isEmpty,
            "facts are never treated as recorded speech or Ask evidence"
        )
        let transcriptHit = factHits.first { $0.kind == .transcript }
        let noteHit = factHits.first { $0.kind == .note }
        expect(
            transcriptHit?.isTranscript == true && MemorySearch.isTranscriptHit(transcriptHit!) == true
                && noteHit?.isNote == true && MemorySearch.isTranscriptHit(noteHit!) == false,
            "notes and recorded speech stay classified distinctly"
        )
        expect(
            Set(factHits.map(\.id)).count == factHits.count,
            "mixed transcript, note and fact hits keep unique identities"
        )

        let suggestedHit = MemorySearch.hits(
            query: "written follow-ups", meetings: meetings, notes: notes, facts: facts
        ).first { $0.fact?.id == suggestedFact.id }
        expect(
            suggestedHit?.kind == .fact && suggestedHit?.fact?.state == .suggested,
            "suggested facts are reviewable and searchable with their state"
        )
        let manualHit = MemorySearch.hits(
            query: "supplier pricing", meetings: meetings, notes: notes, facts: facts
        ).first { $0.fact?.id == manualFact.id }
        expect(
            manualHit?.kind == .fact
                && manualHit?.fact?.category == .manual
                && manualHit?.fact?.provenance == nil
                && manualHit?.fact?.sourceTitle == nil
                && manualHit?.title == "Manual memory"
                && manualHit?.source.kind == .note
                && manualHit?.source.id == manualFact.id,
            "an unsourced manual fact is searchable and honest about having no linked record"
        )

        let notesOnlyFacts = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(sources: .notes), facts: facts
        )
        expect(
            !notesOnlyFacts.isEmpty && notesOnlyFacts.allSatisfy { $0.kind == .note },
            "the notes source filter never relabels facts as notes"
        )
        let meetingsOnlyFacts = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(sources: .meetings), facts: facts
        )
        expect(
            !meetingsOnlyFacts.isEmpty && meetingsOnlyFacts.allSatisfy { $0.kind == .transcript },
            "the meetings source filter returns recorded speech only"
        )
        let allSourcesFacts = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(sources: .all), facts: facts
        )
        expect(
            allSourcesFacts.contains { $0.fact?.id == confirmedFact.id }
                && allSourcesFacts.contains { $0.kind == .note }
                && allSourcesFacts.contains { $0.kind == .transcript },
            "the all-sources filter includes facts, notes and transcripts with distinct kinds"
        )

        let lastWeekFacts = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(dateRange: lastWeekRange, sources: .all), facts: facts
        )
        expect(
            lastWeekFacts.contains { $0.fact?.id == confirmedFact.id }
                && lastWeekFacts.contains { $0.fact?.id == noteFact.id },
            "facts linked to a passage or note in the date window are returned"
        )
        let thisWeekFacts = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(dateRange: thisWeekRange, sources: .all), facts: facts
        )
        expect(
            !thisWeekFacts.contains { $0.kind == .fact },
            "facts whose linked passage or note is outside the window are excluded"
        )
        let lastWeekManual = MemorySearch.hits(
            query: "supplier pricing", meetings: meetings, notes: notes,
            filters: SearchFilters(dateRange: lastWeekRange), facts: facts
        )
        let thisWeekManual = MemorySearch.hits(
            query: "supplier pricing", meetings: meetings, notes: notes,
            filters: SearchFilters(dateRange: thisWeekRange), facts: facts
        )
        expect(
            lastWeekManual.contains { $0.fact?.id == manualFact.id }
                && !thisWeekManual.contains { $0.fact?.id == manualFact.id },
            "an unsourced manual fact is dated by its own updated date"
        )

        let jenFacts = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes,
            filters: SearchFilters(people: ["Jen"]), facts: facts
        )
        expect(
            jenFacts.contains { $0.fact?.id == confirmedFact.id }
                && !jenFacts.contains { $0.fact?.id == noteFact.id },
            "the people filter matches a fact through its linked meeting, not an unrelated note"
        )
        let jenManual = MemorySearch.hits(
            query: "supplier pricing", meetings: meetings, notes: notes,
            filters: SearchFilters(people: ["Jen"]), facts: facts
        )
        expect(
            !jenManual.contains { $0.fact?.id == manualFact.id },
            "a people filter excludes an unsourced fact whose text does not mention the name"
        )

        let factBrowse = MemorySearch.browsing(
            meetings: meetings, notes: notes,
            filters: SearchFilters(dateRange: lastWeekRange), facts: facts
        )
        expect(
            factBrowse.contains { $0.fact?.id == confirmedFact.id }
                && factBrowse.contains { $0.fact?.id == manualFact.id }
                && factBrowse.contains { $0.fact?.id == suggestedFact.id }
                && factBrowse.contains { $0.fact?.id == noteFact.id }
                && !factBrowse.contains { $0.fact?.id == rejectedFact.id },
            "filtered browsing lists visible facts and never rejected ones"
        )

        let factAlias = VocabularyEntry(alias: "share sheet", canonical: "export button")
        let aliasFactHits = MemorySearch.hits(
            query: "share sheet", meetings: meetings, notes: notes,
            vocabulary: [factAlias], facts: [confirmedFact]
        )
        expect(
            aliasFactHits.contains { $0.fact?.id == confirmedFact.id },
            "personal vocabulary aliases widen fact matching like notes and transcripts"
        )

        let factSnapshot = SearchSnapshot(meetings: meetings, notes: notes, facts: facts)
        let directFactHits = MemorySearch.hits(
            query: "export button", meetings: meetings, notes: notes, facts: facts
        )
        let snapshotFactOutcome = factSnapshot.outcome(query: "export button", filters: .none)
        expect(
            snapshotFactOutcome.hits == directFactHits && !snapshotFactOutcome.hits.isEmpty,
            "off-main snapshot retrieval carries facts and matches direct retrieval exactly"
        )
        let emptySnapshotOutcome = SearchSnapshot(meetings: meetings, notes: notes)
            .outcome(query: "export button", filters: .none)
        expect(
            !emptySnapshotOutcome.hits.contains { $0.kind == .fact },
            "a snapshot without facts keeps the previous results"
        )
        let filteredFactOutcome = factSnapshot.outcome(
            query: "supplier pricing",
            filters: SearchFilters(dateRange: lastWeekRange, sources: .all)
        )
        expect(
            filteredFactOutcome.hits.contains { $0.fact?.id == manualFact.id }
                && filteredFactOutcome.hits == MemorySearch.hits(
                    query: "supplier pricing", meetings: meetings, notes: notes,
                    filters: SearchFilters(dateRange: lastWeekRange, sources: .all),
                    facts: facts
                ),
            "snapshot retrieval applies filters to facts consistently"
        )

        // MARK: - R2: claim-level answer validation

        let debate = meeting(
            "00000000-0000-0000-0000-0000000000D1",
            title: "API debate",
            at: date(2026, 12, 8, 10),
            lines: [
                (0, "We decided to keep the API for the launch"),
                (120, "The battery test still needs an owner"),
                (300, "Actually we changed the API decision and will remove the API before launch")
            ]
        )
        let debateHits = MemorySearch.hits(query: "API", meetings: [debate], notes: [])
        let debateEvidence = MemorySearch.evidence(from: debateHits, meetings: [debate])
        expect(
            debateEvidence.count == 2
                && debateEvidence[0].sourceText.contains("keep the API")
                && debateEvidence[1].sourceText.contains("remove the API")
                && debateEvidence.allSatisfy { $0.occurredAt != nil },
            "Ask evidence carries the verbatim quotes and occurrence times needed for validation"
        )

        let supportedAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API [1].\nCITATIONS: 1",
            evidence: debateEvidence
        )
        expect(
            supportedAnswer?.abstained == false
                && supportedAnswer?.citations == [1]
                && supportedAnswer?.claims.count == 1
                && supportedAnswer?.claims.first?.isSupported == true
                && supportedAnswer?.claims.first?.citations == [1]
                && supportedAnswer?.text == "We decided to keep the API.",
            "a claim supported by its cited quote passes and strips the inline marker"
        )

        let multiClaimAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API [1]. Later we changed the decision and will remove the API [2].\nCITATIONS: 1, 2",
            evidence: debateEvidence
        )
        expect(
            multiClaimAnswer?.abstained == false
                && multiClaimAnswer?.claims.count == 2
                && multiClaimAnswer?.claims.allSatisfy { $0.isSupported } == true
                && multiClaimAnswer?.claims.map(\.citations) == [[1], [2]]
                && multiClaimAnswer?.citations == [1, 2],
            "each material claim is validated against its own cited quote"
        )

        let wrongQuoteAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API [2].\nCITATIONS: 2",
            evidence: debateEvidence
        )
        expect(
            wrongQuoteAnswer?.abstained == true
                && wrongQuoteAnswer?.abstentionReason == .unsupportedClaim
                && wrongQuoteAnswer?.citations.isEmpty == true
                && wrongQuoteAnswer?.claims.first?.isSupported == false,
            "a valid citation number whose quote does not support the claim abstains"
        )

        let inventedNumberAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep 5 APIs [1].\nCITATIONS: 1",
            evidence: debateEvidence
        )
        expect(
            inventedNumberAnswer?.abstained == true
                && inventedNumberAnswer?.abstentionReason == .unsupportedClaim,
            "an invented number in a claim is rejected even when its citation exists"
        )

        let inventedNameAnswer = MemorySearch.parseAnswer(
            "ANSWER: Maya decided to keep the API [1].\nCITATIONS: 1",
            evidence: debateEvidence
        )
        expect(
            inventedNameAnswer?.abstained == true
                && inventedNameAnswer?.abstentionReason == .unsupportedClaim,
            "an invented name in a claim is rejected even when its citation exists"
        )

        let negatedAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided not to keep the API [1].\nCITATIONS: 1",
            evidence: debateEvidence
        )
        expect(
            negatedAnswer?.abstained == true
                && negatedAnswer?.abstentionReason == .unsupportedClaim,
            "a claim that reverses the quote's negation is rejected"
        )

        let unmarkedGlobalAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API.\nCITATIONS: 1",
            evidence: debateEvidence
        )
        expect(
            unmarkedGlobalAnswer?.abstained == false
                && unmarkedGlobalAnswer?.claims.first?.citations == [1]
                && unmarkedGlobalAnswer?.claims.first?.isSupported == true,
            "a reply without inline markers applies the CITATIONS line per claim and still validates"
        )
        let unmarkedWrongGlobal = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API.\nCITATIONS: 2",
            evidence: debateEvidence
        )
        expect(
            unmarkedWrongGlobal?.abstained == true
                && unmarkedWrongGlobal?.abstentionReason == .unsupportedClaim,
            "global citations do not bypass claim-level validation"
        )

        let missingClaimCitation = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API [1]. The weather is sunny.",
            evidence: debateEvidence
        )
        expect(
            missingClaimCitation?.abstained == true
                && missingClaimCitation?.abstentionReason == .missingClaimCitation
                && missingClaimCitation?.claims.count == 2
                && missingClaimCitation?.claims[1].citations.isEmpty == true,
            "a material claim with no valid citation abstains instead of showing the answer"
        )

        let noCitationLine = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API.",
            evidence: debateEvidence
        )
        expect(noCitationLine == nil, "an answer with no citation line and no inline citations is rejected")

        let mixedSupportedAndUnsupported = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API [1]. Maya approved the budget [1].\nCITATIONS: 1",
            evidence: debateEvidence
        )
        expect(
            mixedSupportedAndUnsupported?.abstained == true
                && mixedSupportedAndUnsupported?.abstentionReason == .unsupportedClaim
                && mixedSupportedAndUnsupported?.claims.count == 2
                && mixedSupportedAndUnsupported?.claims[0].isSupported == true
                && mixedSupportedAndUnsupported?.claims[1].isSupported == false,
            "one unsupported material claim is enough to abstain"
        )

        let modelAbstention = MemorySearch.parseAnswer(
            "ANSWER: Insufficient evidence",
            evidence: debateEvidence
        )
        expect(
            modelAbstention?.abstained == true
                && modelAbstention?.abstentionReason == .modelDeclined
                && modelAbstention?.citations.isEmpty == true,
            "an explicit Insufficient evidence reply still abstains"
        )

        let noEvidenceAnswer = MemorySearch.parseAnswer(
            "ANSWER: We decided to keep the API [1].\nCITATIONS: 1",
            evidence: []
        )
        expect(
            noEvidenceAnswer?.abstained == true
                && noEvidenceAnswer?.abstentionReason == .noEvidence
                && noEvidenceAnswer?.citations.isEmpty == true,
            "a reply with no available evidence abstains"
        )

        // MARK: - R2: conflict and later-change handling

        expect(
            supportedAnswer?.conflicts.count == 1
                && supportedAnswer?.conflicts.first?.earlier == 1
                && supportedAnswer?.conflicts.first?.later == 2
                && supportedAnswer?.conflicts.first?.kind == .laterChange
                && supportedAnswer?.conflicts.first?.notice.contains("1") == true
                && supportedAnswer?.conflicts.first?.notice.contains("2") == true,
            "citing only the earlier account still surfaces a later reversal in the evidence"
        )
        expect(
            multiClaimAnswer?.conflicts.first?.kind == .laterChange
                && multiClaimAnswer?.conflicts.first?.reason.contains("opposing") == true,
            "conflicting passages are surfaced with their opposing terms"
        )

        let sameMoment = date(2026, 12, 8, 12)
        let accountHitA = SearchHit(
            source: MemoryLink(kind: .meeting, id: planning.id),
            segmentID: "en-US:0",
            title: "Account A",
            text: "We will keep the API",
            timestamp: "0s",
            locale: "en-US"
        )
        let accountHitB = SearchHit(
            source: MemoryLink(kind: .meeting, id: board.id),
            segmentID: "en-US:0",
            title: "Account B",
            text: "We will remove the API",
            timestamp: "0s",
            locale: "en-US"
        )
        let conflictEvidence = [
            AskEvidence(number: 1, hit: accountHitA, sourceText: "We will keep the API", occurredAt: sameMoment),
            AskEvidence(number: 2, hit: accountHitB, sourceText: "We will remove the API", occurredAt: sameMoment)
        ]
        let conflictingParsed = MemorySearch.parseAnswer(
            "ANSWER: We will keep the API [1].\nCITATIONS: 1",
            evidence: conflictEvidence
        )
        expect(
            conflictingParsed?.abstained == false
                && conflictingParsed?.conflicts.count == 1
                && conflictingParsed?.conflicts.first?.kind == .conflictingAccounts
                && conflictingParsed?.conflicts.first?.earlier == 1
                && conflictingParsed?.conflicts.first?.later == 2
                && conflictingParsed?.conflicts.first?.notice.contains("conflict") == true,
            "same-time conflicting accounts are surfaced without inventing an ordering change"
        )

        let unrelatedEvidence = [
            AskEvidence(number: 1, hit: accountHitA, sourceText: "We will keep the API", occurredAt: sameMoment),
            AskEvidence(
                number: 2,
                hit: accountHitB,
                sourceText: "The battery test still needs an owner",
                occurredAt: sameMoment.addingTimeInterval(60)
            )
        ]
        let unrelatedParsed = MemorySearch.parseAnswer(
            "ANSWER: We will keep the API [1].\nCITATIONS: 1",
            evidence: unrelatedEvidence
        )
        expect(
            unrelatedParsed?.abstained == false && unrelatedParsed?.conflicts.isEmpty == true,
            "unrelated evidence does not invent a conflict"
        )

        let laterDatedParsed = MemorySearch.parseAnswer(
            "ANSWER: We will keep the API [1].\nCITATIONS: 1",
            evidence: [
                AskEvidence(
                    number: 1,
                    hit: accountHitA,
                    sourceText: "We will keep the API",
                    occurredAt: sameMoment
                ),
                AskEvidence(
                    number: 2,
                    hit: accountHitB,
                    sourceText: "We will remove the API",
                    occurredAt: sameMoment.addingTimeInterval(3600)
                )
            ]
        )
        expect(
            laterDatedParsed?.conflicts.first?.kind == .laterChange
                && laterDatedParsed?.conflicts.first?.later == 2,
            "a conflicting account from a later occurrence is surfaced as a later change"
        )

        // MARK: - R6: reopening older sessions and meeting/topic scopes

        let meetingScope = ChatScope.meeting(planning.id)
        expect(
            meetingScope.kind == .meeting
                && meetingScope.meetingID == planning.id
                && meetingScope.identity == "meeting:\(planning.id.uuidString)"
                && meetingScope.displayName == "Meeting chat"
                && ChatHistory.title(for: meetingScope) == "Meeting chat",
            "a meeting scope is an existing ChatScope value with a content-free title"
        )

        let meetingAppended = ChatHistory.appending(
            ChatHistory.turn(
                question: "What did we decide about the export button?",
                answer: "It stays out of the build.",
                citations: [citation],
                at: date(2026, 12, 9, 12)
            ),
            to: nextDay.sessions,
            scope: meetingScope,
            now: date(2026, 12, 9, 12),
            calendar: calendar
        )
        expect(
            meetingAppended.sessions.count == nextDay.sessions.count + 1
                && ChatHistory.currentSession(for: meetingScope, in: meetingAppended.sessions)?.id
                    == meetingAppended.sessionID
                && ChatHistory.session(meetingAppended.sessionID, in: meetingAppended.sessions)?.scope == meetingScope,
            "selecting a meeting scope focuses its stored session for reopening"
        )
        expect(
            ChatHistory.currentSession(for: .meeting(board.id), in: meetingAppended.sessions) == nil,
            "a scope with no stored session reports none instead of inventing one"
        )

        let meetingFollowUp = ChatHistory.appending(
            ChatHistory.turn(
                question: "And the API?",
                answer: "It is kept.",
                at: date(2026, 12, 9, 12, 10)
            ),
            to: meetingAppended.sessions,
            scope: meetingScope,
            now: date(2026, 12, 9, 12, 10),
            calendar: calendar
        )
        expect(
            meetingFollowUp.sessions.count == meetingAppended.sessions.count
                && meetingFollowUp.sessionID == meetingAppended.sessionID
                && ChatHistory.session(meetingAppended.sessionID, in: meetingFollowUp.sessions)?.turns.count == 2,
            "a same-day follow-up stays in the selected meeting session"
        )
        expect(
            ChatHistory.followUpContext(
                for: ChatHistory.session(meetingAppended.sessionID, in: meetingFollowUp.sessions)
            )?.contains("What did we decide about the export button?") == true
                && ChatHistory.followUpContext(
                    for: ChatHistory.session(meetingAppended.sessionID, in: meetingFollowUp.sessions)
                )?.contains("And the API?") == true,
            "the reopened meeting session carries its prior turns as follow-up context"
        )

        let nextDayMeeting = ChatHistory.appending(
            ChatHistory.turn(
                question: "Anything new about the API?",
                answer: "No.",
                at: date(2026, 12, 10, 12)
            ),
            to: meetingFollowUp.sessions,
            scope: meetingScope,
            now: date(2026, 12, 10, 12),
            calendar: calendar
        )
        expect(
            nextDayMeeting.sessions.count == meetingFollowUp.sessions.count + 1
                && nextDayMeeting.sessionID != meetingAppended.sessionID
                && ChatHistory.currentSession(for: meetingScope, in: nextDayMeeting.sessions)?.id
                    == nextDayMeeting.sessionID
                && ChatHistory.session(meetingAppended.sessionID, in: nextDayMeeting.sessions)?.turns.count == 2,
            "a newer meeting session wins currentSession while the older session stays reopenable by id"
        )

        let topicScope = ChatScope.topic("Budget")
        let topicSession = otherScope.sessions.first { $0.id == otherScope.sessionID }
        expect(
            topicScope.identity == "topic:budget"
                && topicSession?.scope == topicScope
                && ChatHistory.currentSession(for: .topic("budget"), in: otherScope.sessions)?.id
                    == otherScope.sessionID,
            "selecting a topic scope finds its stored session case-insensitively"
        )
        let nextDayTopic = ChatHistory.appending(
            ChatHistory.turn(
                question: "What changed in the budget?",
                answer: "It was approved.",
                at: date(2026, 12, 12, 9)
            ),
            to: otherScope.sessions,
            scope: topicScope,
            now: date(2026, 12, 12, 9),
            calendar: calendar
        )
        expect(
            ChatHistory.currentSession(for: .topic("budget"), in: nextDayTopic.sessions)?.id
                == nextDayTopic.sessionID
                && ChatHistory.session(otherScope.sessionID, in: nextDayTopic.sessions)?.turns.first?.question == "Budget?",
            "the newest topic session is current while an older one reopens by its id"
        )
        expect(
            ChatHistory.session(recorded.sessionID, in: nextDay.sessions)?.id == recorded.sessionID
                && ChatHistory.currentSession(for: scope, in: nextDay.sessions)?.id == nextDay.sessionID,
            "reopening an older day session by id still works after a newer one exists"
        )

        let meetingPreview = ChatHistory.preview(
            for: meetingFollowUp.sessions.first { $0.id == meetingFollowUp.sessionID }!
        )
        let topicPreview = ChatHistory.preview(for: topicSession ?? ChatSession(scope: topicScope))
        expect(
            meetingPreview.lockScreenText == "Meeting chat · 2 questions"
                && !meetingPreview.lockScreenText.contains(planning.title)
                && !meetingPreview.lockScreenText.contains("export")
                && topicPreview.lockScreenText == "Topic chat · 1 question"
                && !topicPreview.lockScreenText.contains("Budget")
                && !topicPreview.lockScreenText.contains("Approved"),
            "meeting and topic chat previews stay content-free for locked screens"
        )

        // MARK: - Natural-language Ask (shared index, meaning route, scope, evidence)

        let recallMeetingID = UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!
        let recallNoteID = UUID(uuidString: "00000000-0000-0000-0000-0000000000E4")!
        let recallFactID = UUID(uuidString: "00000000-0000-0000-0000-0000000000E5")!
        let recallWeek = date(2026, 12, 8, 10)      // inside last week (Mon 7 – Sun 13 Dec)
        let recallToday = date(2026, 12, 15, 9)     // today

        var recallMeeting = MeetingRecord(
            id: recallMeetingID,
            title: "Apollo launch review",
            createdAt: recallWeek,
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US",
                    seconds: 0,
                    text: "[0s] Jen said we will launch Apollo on Friday.\n[60s] We decided to keep the legacy checkout flow.\n[120s] The battery test still needs an owner.\n[180s] Actually, we changed our mind: remove it before launch."
                ),
                MeetingTranscriptPass(
                    locale: "zh-CN",
                    seconds: 0,
                    text: "[0s] 生产计划改成五十台设备。\n[30s] 电池测试谁负责？"
                )
            ]
        )
        recallMeeting.speakerNames = [1: "Jen"]
        recallMeeting.actionItems = [
            ProposedActionItem(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!,
                text: "Jen sends the launch checklist",
                evidence: "The battery test still needs an owner.",
                sourceID: "en-US:2",
                sourceText: "The battery test still needs an owner.",
                owner: "Jen",
                due: "Friday",
                confirmed: true
            ),
            ProposedActionItem(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000F2")!,
                text: "Old completed task",
                evidence: "Jen said we will launch Apollo on Friday.",
                sourceID: "en-US:0",
                sourceText: "Jen said we will launch Apollo on Friday.",
                confirmed: true,
                completed: true
            )
        ]
        let recallOther = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E2")!,
            title: "Other project sync",
            createdAt: recallWeek,
            passes: [MeetingTranscriptPass(locale: "en-US", seconds: 0, text: "[0s] Sam said the budget is approved.")]
        )
        let recallLate = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E3")!,
            title: "Apollo follow-up",
            createdAt: recallToday,
            passes: [MeetingTranscriptPass(locale: "en-US", seconds: 0, text: "[0s] Apollo launch checklist is on track.")]
        )
        let recallNote = NoteRecord(
            id: recallNoteID,
            title: "Launch note",
            body: "Apollo launch checklist: Jen owns the checklist and the launch stays on Friday.",
            modifiedAt: recallWeek.addingTimeInterval(3600),
            links: [MemoryLink(kind: .meeting, id: recallMeetingID)]
        )
        let recallFact = MemoryFact(
            id: recallFactID,
            category: .interesting,
            text: "Jen prefers written follow-ups before launch",
            source: MemoryFactSource(kind: .meeting, id: recallMeetingID, segmentID: "en-US:0"),
            state: .confirmed,
            createdAt: recallWeek,
            updatedAt: recallWeek,
            evidence: "Jen said we will launch Apollo on Friday."
        )
        let recallVocabulary = [VocabularyEntry(alias: "Product X", canonical: "Apollo")]
        let recallMeetings = [recallMeeting, recallOther, recallLate]
        let recallNotes = [recallNote]
        let recallFacts = [recallFact]

        let releaseNL = MemorySearch.askRetrieval(
            question: "What did I discuss with Jen about Product X last week?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts,
            now: now,
            calendar: calendar
        )
        expect(
            releaseNL.interpretation.dateRange?.start == date(2026, 12, 7)
                && releaseNL.interpretation.dateRange?.end == date(2026, 12, 14)
                && releaseNL.interpretation.datePhrase == "last week",
            "NL Ask interprets last week in the user's calendar"
        )
        expect(
            releaseNL.interpretation.people == ["Jen"],
            "NL Ask reads a stored speaker name in the question as a people constraint"
        )
        expect(
            releaseNL.interpretation.projectAliases.contains { $0.contains("Apollo") },
            "NL Ask widens a project alias through the personal vocabulary"
        )
        expect(
            !releaseNL.evidence.isEmpty
                && releaseNL.evidence.allSatisfy { item in
                    item.hit.source.id == recallMeetingID || item.hit.source.id == recallNoteID
                },
            "release question retrieval stays inside last week and the named person/alias records"
        )

        let factoryMeeting = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E6")!,
            title: "工厂周会",
            createdAt: recallToday,
            passes: [MeetingTranscriptPass(
                locale: "zh-CN",
                seconds: 0,
                text: "[0s] 生产计划改成五十台设备。\n[30s] 电池测试谁负责？"
            )]
        )
        let enToZh = MemorySearch.askRetrieval(
            question: "What changed in the production plan?",
            meetings: [factoryMeeting],
            notes: [],
            now: now,
            calendar: calendar
        )
        expect(
            enToZh.evidence.count == 1
                && enToZh.evidence[0].sourceText.contains("生产计划改成五十台设备")
                && enToZh.interpretation.meaning.matchedAcrossMeaning == true,
            "English Ask question finds the Mandarin decision line through the on-device concept route"
        )
        expect(
            enToZh.interpretation.meaning.conceptCount >= 30
                && enToZh.interpretation.meaning.languages == ["en", "zh", "ms"]
                && enToZh.interpretation.meaning.summary.contains("concept")
                && !enToZh.interpretation.meaning.semanticRerank.isEmpty,
            "meaning coverage reports the real local route, its languages and concept count"
        )

        let batteryMeeting = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E7")!,
            title: "Battery review",
            createdAt: recallToday,
            passes: [MeetingTranscriptPass(
                locale: "en-US",
                seconds: 0,
                text: "[0s] The battery test still needs an owner."
            )]
        )
        let zhToEn = MemorySearch.askRetrieval(
            question: "电池测试谁负责？",
            meetings: [batteryMeeting],
            notes: [],
            now: now,
            calendar: calendar
        )
        expect(
            zhToEn.evidence.count == 1
                && zhToEn.evidence[0].sourceText.contains("battery test")
                && zhToEn.interpretation.meaning.matchedAcrossMeaning == true,
            "Mandarin Ask question finds the English battery-test line through the on-device concept route"
        )

        let exactOutcome = MemorySearch.askRetrieval(
            question: "What changed for \"五十台\"?",
            meetings: [factoryMeeting],
            notes: [],
            now: now,
            calendar: calendar
        )
        expect(
            exactOutcome.interpretation.exactPhrases == ["五十台"]
                && exactOutcome.evidence.count == 1
                && exactOutcome.evidence.allSatisfy { $0.sourceText.contains("五十台") },
            "quoted exact terms are hard constraints for Ask retrieval"
        )

        let notesOutcome = MemorySearch.askRetrieval(
            question: "What do my notes say about the launch?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts,
            now: now,
            calendar: calendar
        )
        expect(
            notesOutcome.interpretation.intent == .notes
                && notesOutcome.evidence.count == 1
                && notesOutcome.evidence[0].hit.kind == .note
                && notesOutcome.evidence[0].hit.source.id == recallNoteID
                && notesOutcome.evidence[0].sourceText == recallNote.body,
            "notes intent answers from matching notes with their own kind and verbatim text"
        )

        let tasksOutcome = MemorySearch.askRetrieval(
            question: "What are my open tasks?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts,
            now: now,
            calendar: calendar
        )
        expect(
            tasksOutcome.interpretation.intent == .tasks
                && tasksOutcome.evidence.count == 1
                && tasksOutcome.evidence[0].hit.kind == .task
                && tasksOutcome.evidence[0].hit.task?.owner == "Jen"
                && tasksOutcome.evidence[0].hit.task?.due == "Friday"
                && tasksOutcome.evidence[0].sourceText.contains("battery test"),
            "tasks intent lists open action items, excludes completed ones and keeps the source line"
        )

        let memoriesOutcome = MemorySearch.askRetrieval(
            question: "What are my preferences?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts,
            now: now,
            calendar: calendar
        )
        expect(
            memoriesOutcome.interpretation.intent == .memories
                && memoriesOutcome.evidence.count == 1
                && memoriesOutcome.evidence[0].hit.kind == .fact
                && memoriesOutcome.evidence[0].hit.fact?.id == recallFactID
                && memoriesOutcome.evidence[0].sourceText == recallFact.text,
            "memories intent answers from reviewable memory facts"
        )
        expect(
            MemorySearch.validate(
                memoriesOutcome.evidence,
                meetings: recallMeetings,
                notes: recallNotes,
                facts: recallFacts
            ) == [true],
            "fact evidence validates against the live fact and its provenance"
        )
        expect(
            MemorySearch.askPrompt(question: "q", evidence: notesOutcome.evidence).contains("Written note")
                && MemorySearch.askPrompt(question: "q", evidence: tasksOutcome.evidence).contains("Action item")
                && MemorySearch.askPrompt(question: "q", evidence: memoriesOutcome.evidence).contains("Reviewable memory"),
            "Ask prompt labels notes, action items and memories distinctly from recorded speech"
        )

        let noteClaim = MemorySearch.parseAnswer(
            "ANSWER: Jen owns the launch checklist [1].\nCITATIONS: 1",
            evidence: notesOutcome.evidence
        )
        expect(
            noteClaim?.abstained == false && noteClaim?.claims.first?.isSupported == true,
            "a claim supported by its cited note passes validation"
        )
        let wrongKindClaim = MemorySearch.parseAnswer(
            "ANSWER: In the transcript, Jen owns the launch checklist [1].\nCITATIONS: 1",
            evidence: notesOutcome.evidence
        )
        expect(
            wrongKindClaim?.abstained == true
                && wrongKindClaim?.abstentionReason == .unsupportedClaim,
            "a note citation may not be presented as recorded transcript speech"
        )
        let taskClaim = MemorySearch.parseAnswer(
            "ANSWER: The battery test still needs an owner [1].\nCITATIONS: 1",
            evidence: tasksOutcome.evidence
        )
        expect(
            taskClaim?.abstained == false && taskClaim?.claims.first?.isSupported == true,
            "a claim quoting the cited source line of an action item passes validation"
        )

        let extractive = MemorySearch.extractiveAnswer(
            question: "What changed in the production plan?",
            evidence: enToZh.evidence
        )
        expect(
            !extractive.abstained
                && extractive.citations == [1]
                && extractive.text.contains("生产计划改成五十台设备"),
            "the no-model extractive fallback quotes the cited source sentence verbatim"
        )

        let reversalMeeting = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E8")!,
            title: "Checkout review",
            createdAt: recallWeek.addingTimeInterval(7200),
            passes: [MeetingTranscriptPass(
                locale: "en-US",
                seconds: 0,
                text: "[0s] We decided to keep the legacy checkout flow.\n[30s] The offsite lunch is on Thursday.\n[60s] Actually, we changed our mind: remove it before launch."
            )]
        )
        let reversalQuestion = "What did we decide about the checkout flow?"
        let reversalOutcome = MemorySearch.askRetrieval(
            question: reversalQuestion,
            meetings: [reversalMeeting],
            notes: [],
            now: now,
            calendar: calendar
        )
        let reversalRepeat = MemorySearch.askRetrieval(
            question: reversalQuestion,
            meetings: [reversalMeeting],
            notes: [],
            now: now,
            calendar: calendar
        )
        expect(
            reversalOutcome.evidence.count == 2
                && reversalOutcome.evidence[0].sourceText.contains("keep the legacy checkout flow")
                && reversalOutcome.evidence[1].sourceText.contains("remove it before launch"),
            "Ask evidence keeps the later reversal next to the earlier decision even when it does not repeat the query words"
        )
        expect(
            reversalOutcome == reversalRepeat
                && reversalOutcome.evidence.map(\.number) == [1, 2],
            "Ask evidence numbering is deterministic across identical calls"
        )

        let scopedMeeting = MemorySearch.askRetrieval(
            question: reversalQuestion,
            meetings: [reversalMeeting, recallMeeting],
            notes: [],
            scope: .meeting(reversalMeeting.id),
            now: now,
            calendar: calendar
        )
        expect(
            !scopedMeeting.evidence.isEmpty
                && scopedMeeting.evidence.allSatisfy { $0.hit.source.id == reversalMeeting.id },
            "a meeting chat scope constrains Ask evidence to that meeting only"
        )
        // Scope to the budget meeting (no checkout passage at all) while the
        // library also contains meetings that DO match the checkout question:
        // the scoped chat must abstain rather than borrowing another meeting.
        let scopedOther = MemorySearch.askRetrieval(
            question: reversalQuestion,
            meetings: [reversalMeeting, recallMeeting, recallOther],
            notes: [],
            scope: .meeting(recallOther.id),
            now: now,
            calendar: calendar
        )
        expect(
            scopedOther.evidence.isEmpty,
            "a meeting scope with no matching passage abstains instead of searching other meetings"
        )
        let dayScope = ChatScope.day(SearchDateRange.dayKey(for: recallToday, calendar: calendar))
        let dayScoped = MemorySearch.askRetrieval(
            question: "What changed in the production plan?",
            meetings: [factoryMeeting, recallMeeting],
            notes: [],
            scope: dayScope,
            now: now,
            calendar: calendar
        )
        expect(
            dayScoped.evidence.count == 1 && dayScoped.evidence[0].hit.source.id == factoryMeeting.id,
            "a day chat scope constrains Ask evidence to passages that happened that day"
        )
        let topicScoped = MemorySearch.askRetrieval(
            question: "Who is responsible?",
            meetings: [batteryMeeting, recallOther],
            notes: [],
            scope: .topic("battery"),
            now: now,
            calendar: calendar
        )
        expect(
            topicScoped.evidence.count == 1 && topicScoped.evidence[0].hit.source.id == batteryMeeting.id,
            "a topic chat scope keeps only passages about that topic"
        )

        let followUpContext = "Q: What did we decide with Jen about Product X last week?\nA: Jen said Apollo launches on Friday."
        let followUpOutcome = MemorySearch.askRetrieval(
            question: "And the deadline?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            priorContext: followUpContext,
            facts: recallFacts,
            now: now,
            calendar: calendar
        )
        expect(
            followUpOutcome.interpretation.followUpUsed
                && followUpOutcome.interpretation.people.contains("Jen")
                && followUpOutcome.interpretation.datePhrase == "last week"
                && followUpOutcome.interpretation.projectAliases.contains { $0.contains("Apollo") }
                && !followUpOutcome.evidence.isEmpty,
            "a follow-up inherits people, date and project alias from the earlier turn"
        )

        var oweMeeting = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000E9")!,
            title: "Apollo pricing review",
            createdAt: recallWeek.addingTimeInterval(10800),
            passes: [MeetingTranscriptPass(
                locale: "en-US",
                seconds: 0,
                text: "[0s] I'll send Jen the updated Apollo pricing deck by Friday.\n[30s] Jen said we will launch Apollo on Friday."
            )]
        )
        oweMeeting.speakerNames = [1: "Jen"]
        oweMeeting.actionItems = [
            ProposedActionItem(
                id: UUID(uuidString: "00000000-0000-0000-0000-0000000000F3")!,
                text: "Send Jen the updated Apollo pricing deck",
                evidence: "I'll send Jen the updated Apollo pricing deck by Friday.",
                sourceID: "en-US:0",
                sourceText: "I'll send Jen the updated Apollo pricing deck by Friday.",
                owner: "Me",
                due: "Friday",
                confirmed: true
            )
        ]
        let oweOutcome = MemorySearch.askRetrieval(
            question: "What do I owe her?",
            meetings: [oweMeeting],
            notes: [],
            vocabulary: recallVocabulary,
            priorContext: followUpContext,
            now: now,
            calendar: calendar
        )
        expect(
            oweOutcome.interpretation.intent == .tasks
                && oweOutcome.interpretation.followUpUsed
                && oweOutcome.interpretation.people == ["Jen"]
                && oweOutcome.interpretation.datePhrase == "last week"
                && oweOutcome.interpretation.projectAliases.contains { $0.contains("Apollo") }
                && oweOutcome.evidence.count == 1
                && oweOutcome.evidence[0].hit.kind == .task
                && oweOutcome.evidence[0].hit.task?.owner == "Me"
                && oweOutcome.evidence[0].hit.text.contains("Send Jen"),
            "an obligation follow-up (what do I owe her?) routes to tasks with inherited person, project and date"
        )
        let oweUnresolved = MemorySearch.askRetrieval(
            question: "What do I owe her?",
            meetings: [oweMeeting],
            notes: [],
            vocabulary: recallVocabulary,
            now: now,
            calendar: calendar
        )
        expect(
            oweUnresolved.interpretation.intent == .tasks && oweUnresolved.evidence.isEmpty,
            "an unresolved 'her' abstains instead of guessing a person or listing every task"
        )
        let oweFinancial = MemorySearch.askRetrieval(
            question: "What do I owe her on the loan?",
            meetings: [oweMeeting],
            notes: [],
            vocabulary: recallVocabulary,
            priorContext: followUpContext,
            now: now,
            calendar: calendar
        )
        expect(
            oweFinancial.interpretation.intent == .recall
                && !oweFinancial.interpretation.followUpUsed
                && oweFinancial.interpretation.people.isEmpty
                && oweFinancial.interpretation.projectAliases.isEmpty
                && oweFinancial.interpretation.datePhrase == nil,
            "a financial owe question is not routed to tasks or inheriting the earlier subject anchors"
        )

        let greetingOutcome = MemorySearch.askRetrieval(
            question: "Hello",
            meetings: recallMeetings,
            notes: recallNotes,
            now: now,
            calendar: calendar
        )
        expect(
            greetingOutcome.interpretation.intent == .greeting
                && greetingOutcome.directReply != nil
                && greetingOutcome.evidence.isEmpty,
            "greetings are answered directly without touching the library"
        )

        let unanswerable = MemorySearch.askRetrieval(
            question: "What did we decide about obsidian telemetry?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts,
            now: now,
            calendar: calendar
        )
        expect(
            unanswerable.evidence.isEmpty && unanswerable.interpretation.meaning.usedFallback,
            "an unanswerable question abstains and says the lexicon fell back to exact words"
        )

        let emptySnapshotAsk = SearchSnapshot(meetings: recallMeetings, notes: recallNotes, vocabulary: recallVocabulary, facts: recallFacts)
            .askOutcome(
                question: "What changed in the production plan?",
                now: now,
                calendar: calendar
            )
        expect(
            emptySnapshotAsk == MemorySearch.askRetrieval(
                question: "What changed in the production plan?",
                meetings: recallMeetings,
                notes: recallNotes,
                vocabulary: recallVocabulary,
                facts: recallFacts,
                now: now,
                calendar: calendar
            ),
            "SearchSnapshot.askOutcome matches direct natural-language Ask retrieval"
        )

        let preparedAsk = MemorySearch.prepareAskIndex(
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts
        )
        let preparedOutcome = MemorySearch.askRetrieval(
            question: "What changed in the production plan?",
            meetings: recallMeetings,
            notes: recallNotes,
            vocabulary: recallVocabulary,
            facts: recallFacts,
            preparedIndex: preparedAsk,
            now: now,
            calendar: calendar
        )
        expect(
            preparedOutcome == MemorySearch.askRetrieval(
                question: "What changed in the production plan?",
                meetings: recallMeetings,
                notes: recallNotes,
                vocabulary: recallVocabulary,
                facts: recallFacts,
                now: now,
                calendar: calendar
            ),
            "a prepared Ask index produces the same outcome as building it per question"
        )

        let openedTurn = ChatHistory.turn(question: "Original", answer: "First", at: date(2026, 12, 9, 10))
        let opened = ChatHistory.appending(openedTurn, to: [], scope: .library, now: date(2026, 12, 9, 10), calendar: calendar)
        let continuedNextDay = ChatHistory.appending(
            ChatHistory.turn(question: "Follow-up", answer: "Second", at: date(2026, 12, 10, 10)),
            to: opened.sessions,
            scope: .library,
            sessionID: opened.sessionID,
            now: date(2026, 12, 10, 10),
            calendar: calendar
        )
        expect(
            continuedNextDay.sessions.count == 1
                && continuedNextDay.sessionID == opened.sessionID
                && ChatHistory.session(opened.sessionID, in: continuedNextDay.sessions)?.turns.count == 2,
            "an explicitly opened session continues across days by sessionID"
        )
        let missingSession = ChatHistory.appending(
            ChatHistory.turn(question: "Wrong thread", answer: "-", at: date(2026, 12, 10, 11)),
            to: otherScope.sessions,
            scope: .library,
            sessionID: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!,
            now: date(2026, 12, 10, 11),
            calendar: calendar
        )
        expect(
            missingSession.sessionID != otherScope.sessionID
                && ChatHistory.session(otherScope.sessionID, in: missingSession.sessions)?.turns.first?.question == "Budget?",
            "an unknown explicit session id never silently appends to another existing thread"
        )

        let factCitation = ChatCitation(
            kind: .meeting,
            sourceID: recallMeetingID,
            segmentID: "en-US:0",
            title: recallMeeting.title,
            quotedText: recallFact.text,
            factID: recallFactID
        )
        let factTurn = ChatTurn(
            question: "Preferences?",
            answer: "Written follow-ups.",
            citations: [factCitation],
            createdAt: recallWeek
        )
        expect(
            !factTurn.isStale(in: recallMeetings, notes: recallNotes, facts: recallFacts)
                && factTurn.isStale(in: recallMeetings, notes: recallNotes, facts: [])
                && !factTurn.isStale(in: recallMeetings, notes: recallNotes),
            "fact citations are checked against the live fact list and stay tolerant without it"
        )

        // MARK: - Report

        report(checks: checks, failures: failures)
    }

    private static func report(checks: Int, failures: [String]) {
        if failures.isEmpty {
            print("check-gate4a: \(checks)/\(checks) passed")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            print("check-gate4a: \(checks - failures.count)/\(checks) passed")
            exit(1)
        }
    }
}
