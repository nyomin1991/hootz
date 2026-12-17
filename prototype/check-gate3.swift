import Foundation

// Standalone regression harness for Gate 3, M4/M5/M7 (no model, no library):
//
//   M4 — local day keys, occurrence (not processing) attribution across
//        midnight, backfill of missed days, idempotent regenerate (equal input
//        writes nothing and keeps `generatedAt`), stale-source invalidation for
//        a corrected or deleted meeting, and honest partial-day coverage.
//   M5 — the summary-language override reaches recap labels, and the recap
//        length / action-item preferences change the deterministic text.
//   M7 — event classification: an explicit future date plus event wording
//        yields one verbatim suggestion, while a past date, an undated mention,
//        a cancelled event, a question, a same-day/ambiguous date, and a
//        commitment sentence all yield nothing. No owner or date is invented.
//   Persistence shape — a meeting without suggestions round-trips with no key
//        (legacy-safe), and a DayRecap round-trips exactly.
//
// Foundation only. Compile on a Mac with Xcode 27:
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/CalendarEventSuggestion.swift \
//     prototype/DayRecap.swift prototype/check-gate3.swift \
//     -o /tmp/hootz-check-gate3
//   /tmp/hootz-check-gate3

@main
struct CheckGate3 {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute
            ))!
        }

        func meeting(
            _ id: String,
            title: String,
            at createdAt: Date,
            lines: [(Double, String)]
        ) -> MeetingRecord {
            let text = lines
                .map { "[\($0.0)s] \($0.1)" }
                .joined(separator: "\n")
            return MeetingRecord(
                id: UUID(uuidString: id)!,
                title: title,
                createdAt: createdAt,
                passes: [MeetingTranscriptPass(locale: "en-US", seconds: 0, text: text)]
            )
        }

        // A session that starts at 23:40 and runs past midnight.
        let overnight = meeting(
            "00000000-0000-0000-0000-00000000C0FF",
            title: "Studio kickoff",
            at: date(2026, 12, 15, 23, 40),
            lines: [
                (0, "Kickoff at the studio."),
                (1800, "We decided to keep the API after midnight."),
                (2400, "I'll send the follow-up deck by Friday.")
            ]
        )
        let overnightID = overnight.id

        // MARK: M4 — day keys and midnight attribution

        let keys = DayRecapPlanner.dayKeys(in: [overnight], calendar: calendar)
        expect(keys == ["2026-12-16", "2026-12-15"], "one overnight session should touch two local days")

        let dayOne = DayRecapPlanner.meetings([overnight], on: "2026-12-15", calendar: calendar)
        let dayTwo = DayRecapPlanner.meetings([overnight], on: "2026-12-16", calendar: calendar)
        expect(dayOne.count == 1 && dayTwo.count == 1, "the overnight session should appear on both days")

        let dayOneSegments = DayRecapPlanner.segments(in: overnight, dayKey: "2026-12-15", calendar: calendar)
        let dayTwoSegments = DayRecapPlanner.segments(in: overnight, dayKey: "2026-12-16", calendar: calendar)
        expect(dayOneSegments.map(\.text) == ["Kickoff at the studio."], "day one should own only the pre-midnight line")
        expect(dayTwoSegments.count == 2, "day two should own the two post-midnight lines")
        expect(
            dayTwoSegments.contains { $0.text.contains("after midnight") },
            "the decision must be attributed by occurrence time, not processing date"
        )

        let brief = RecapPreferences(includeActionItems: true, length: .brief, privateNotifications: false)
        let dayOneRecap = DayRecapPlanner.compose(
            dayKey: "2026-12-15",
            meetings: [overnight],
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 9)
        )
        let dayTwoRecap = DayRecapPlanner.compose(
            dayKey: "2026-12-16",
            meetings: [overnight],
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 9)
        )
        expect(dayOneRecap.text.contains("Kickoff at the studio."), "day one recap should quote its own line")
        expect(
            !dayOneRecap.text.contains("after midnight"),
            "a post-midnight passage must not leak into the previous day's recap"
        )
        expect(
            dayTwoRecap.text.contains("after midnight"),
            "day two recap should carry the post-midnight decision"
        )
        expect(
            !dayTwoRecap.text.contains("Kickoff at the studio."),
            "the pre-midnight line must not leak into the next day's recap"
        )
        expect(dayTwoRecap.meetingIDs == [overnightID], "a linked meeting id must be grounded")

        // MARK: M4 — backfill and idempotent regenerate

        let older = meeting(
            "00000000-0000-0000-0000-0000000000B2",
            title: "Investor sync",
            at: date(2026, 12, 14, 10),
            lines: [(0, "We decided to go with vendor B.")]
        )
        let today = meeting(
            "00000000-0000-0000-0000-0000000000A1",
            title: "Pricing review",
            at: date(2026, 12, 15, 9),
            lines: [(0, "The pricing page ships on 20 December 2026.")]
        )
        let library = [older, today, overnight]

        let firstPass = DayRecapPlanner.refresh(
            existing: [],
            meetings: library,
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 9)
        )
        expect(firstPass.didChange, "an empty store with meetings should backfill recaps")
        expect(
            Set(firstPass.rebuiltDayKeys) == ["2026-12-15", "2026-12-16", "2026-12-14"],
            "every missed day should be backfilled"
        )
        expect(firstPass.recaps.count == 3, "one recap per local day")
        for recap in firstPass.recaps {
            let reference = DayRecapPlanner.compose(
                dayKey: recap.dayKey,
                meetings: library,
                preferences: brief,
                calendar: calendar,
                now: recap.generatedAt
            )
            expect(recap == reference, "indexed refresh must match explicit composition for \(recap.dayKey)")
        }
        var cancellationChecks = 0
        let cancelledRefresh = DayRecapPlanner.refresh(
            existing: firstPass.recaps,
            meetings: [overnight],
            preferences: brief,
            calendar: calendar,
            isCancelled: {
                cancellationChecks += 1
                return cancellationChecks == 3
            }
        )
        expect(!cancelledRefresh.didChange && cancelledRefresh.recaps == firstPass.recaps,
               "cancellation partway through planning must not remove or replace saved recaps")

        let reopenedIndex: DayRecapPlanner.MembershipIndex? = firstPass.membershipIndex.flatMap { index in
            guard let data = try? JSONEncoder().encode(index) else { return nil }
            return try? JSONDecoder().decode(DayRecapPlanner.MembershipIndex.self, from: data)
        }
        expect(reopenedIndex == firstPass.membershipIndex, "membership survives an encode/decode round trip")
        let secondPass = DayRecapPlanner.refresh(
            existing: firstPass.recaps,
            meetings: library,
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 12),
            membershipIndex: reopenedIndex
        )
        expect(firstPass.parsedMembershipCount == library.count, "a legacy library builds membership once per meeting")
        expect(secondPass.parsedMembershipCount == 0, "an unchanged library must not parse transcripts to discover days")
        expect(!secondPass.didChange, "an unchanged library should not rewrite any recap")
        expect(secondPass.recaps == firstPass.recaps, "an idempotent pass must keep every recap byte-for-byte")
        let storedDay = secondPass.recaps.first { $0.dayKey == "2026-12-15" }
        expect(
            storedDay?.generatedAt == date(2026, 12, 17, 9),
            "an unchanged recap must keep its original generatedAt"
        )
        var shiftedCalendar = calendar
        shiftedCalendar.timeZone = TimeZone(secondsFromGMT: 7 * 3_600)!
        let shifted = DayRecapPlanner.refresh(
            existing: firstPass.recaps,
            meetings: library,
            preferences: brief,
            calendar: shiftedCalendar,
            membershipIndex: reopenedIndex
        )
        expect(shifted.parsedMembershipCount == library.count, "time-zone changes invalidate membership")
        expect(shifted.recaps.allSatisfy { recap in
            DayRecapPlanner.compose(dayKey: recap.dayKey, meetings: library, preferences: brief,
                                    calendar: shiftedCalendar, now: recap.generatedAt) == recap
        }, "time-zone refresh matches explicit day composition")

        // MARK: M4 — stale source: correction

        var corrected = older
        corrected.passes = [MeetingTranscriptPass(
            locale: "en-US",
            seconds: 0,
            text: "[0s] We decided to go with vendor C instead."
        )]
        corrected.transcriptRevision = 1
        let correctedPass = DayRecapPlanner.refresh(
            existing: firstPass.recaps,
            meetings: [corrected, today, overnight],
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 13),
            membershipIndex: secondPass.membershipIndex
        )
        expect(correctedPass.parsedMembershipCount == 1, "only the edited transcript needs new membership")
        expect(
            correctedPass.rebuiltDayKeys == ["2026-12-14"],
            "only the corrected day should be rebuilt"
        )
        let correctedDay = correctedPass.recaps.first { $0.dayKey == "2026-12-14" }
        expect(correctedDay?.text.contains("vendor C") == true, "the rebuild should use the corrected line")
        expect(
            correctedDay?.text.contains("vendor B") == false,
            "the old wording must not survive in the rebuilt recap"
        )

        // MARK: M4 — stale source: deletion

        let deletedPass = DayRecapPlanner.refresh(
            existing: correctedPass.recaps,
            meetings: [today, overnight],
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 14),
            membershipIndex: correctedPass.membershipIndex
        )
        expect(deletedPass.parsedMembershipCount == 0, "a deletion reuses remaining meetings' cached membership")
        expect(
            deletedPass.removedDayKeys == ["2026-12-14"],
            "a day with no remaining meeting should drop its recap"
        )
        expect(
            !deletedPass.recaps.contains { $0.meetingIDs.contains(older.id) },
            "no recap may cite a deleted meeting"
        )

        // MARK: M4 — honest partial coverage

        let empty = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000E000")!,
            title: "Still importing",
            createdAt: date(2026, 12, 15, 11),
            passes: []
        )
        let partial = DayRecapPlanner.compose(
            dayKey: "2026-12-15",
            meetings: [today, empty],
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 9)
        )
        expect(partial.coverage.eligibleMeetingCount == 2, "both meetings are eligible")
        expect(partial.coverage.includedMeetingCount == 1, "only the transcribed meeting is included")
        expect(partial.coverage.pendingMeetingCount == 1, "the untranscribed meeting is still processing")
        expect(!partial.coverage.isComplete, "a partially processed day is never complete")
        expect(
            partial.coverage.note?.contains("Still processing 1") == true,
            "the coverage note should surface the pending count"
        )

        let queuedPartial = DayRecapPlanner.compose(
            dayKey: "2026-12-15",
            meetings: [today],
            preferences: brief,
            calendar: calendar,
            now: date(2026, 12, 17, 9),
            additionalPendingCount: 2
        )
        expect(
            queuedPartial.coverage.pendingMeetingCount == 2
                && queuedPartial.coverage.eligibleMeetingCount == 3,
            "queued work counts as pending, not as a completed meeting"
        )
        expect(
            DayRecapPlanner.coverageNote(eligible: 1, included: 1, pending: 0) == nil,
            "a complete day carries no partial note"
        )

        // MARK: M5 — summary language and preferences

        let decisionMeeting = meeting(
            "00000000-0000-0000-0000-0000000000D3",
            title: "Decision sync",
            at: date(2026, 12, 15, 9),
            lines: [(0, "We decided to go with vendor B.")]
        )
        let englishRecap = DayRecapPlanner.compose(
            dayKey: "2026-12-15",
            meetings: [decisionMeeting],
            preferences: brief,
            languagePreference: .english,
            calendar: calendar,
            now: date(2026, 12, 17, 9)
        )
        let chineseRecap = DayRecapPlanner.compose(
            dayKey: "2026-12-15",
            meetings: [decisionMeeting],
            preferences: brief,
            languagePreference: .chinese,
            calendar: calendar,
            now: date(2026, 12, 17, 9)
        )
        expect(englishRecap.text.contains("Decided:"), "the English override should label decisions in English")
        expect(chineseRecap.text.contains("决定："), "the Chinese override should label decisions in Chinese")
        expect(
            englishRecap.language == "english" && chineseRecap.language == "chinese",
            "the stored recap should record the language it used"
        )
        expect(
            englishRecap.inputKey != chineseRecap.inputKey,
            "a language change must be visible to the staleness signature"
        )
        expect(
            englishRecap.text.contains("We decided to go with vendor B."),
            "labels are the only authored words; the sentence stays verbatim"
        )

        let noActions = RecapPreferences(includeActionItems: false, length: .brief, privateNotifications: false)
        let actionMeeting = meeting(
            "00000000-0000-0000-0000-0000000000E4",
            title: "Planning",
            at: date(2026, 12, 15, 9),
            lines: [(0, "I'll send the investor deck by Friday.")]
        )
        let withActions = DayRecapPlanner.compose(
            dayKey: "2026-12-15", meetings: [actionMeeting], preferences: brief,
            calendar: calendar, now: date(2026, 12, 17, 9)
        )
        let withoutActions = DayRecapPlanner.compose(
            dayKey: "2026-12-15", meetings: [actionMeeting], preferences: noActions,
            calendar: calendar, now: date(2026, 12, 17, 9)
        )
        expect(withActions.text.contains("Action:"), "the include-action-items preference should add commitment lines")
        expect(
            !withoutActions.text.contains("Action:"),
            "turning action items off should remove commitment lines"
        )
        expect(
            withActions.inputKey != withoutActions.inputKey,
            "a text-affecting preference must invalidate the stored recap"
        )

        // MARK: M7 — event classification

        func eventSegments(_ lines: [(Double, String)], leadingBlank: Bool = false) -> [TranscriptSegment] {
            let body = lines.map { "[\($0.0)s] \($0.1)" }.joined(separator: "\n")
            let text = leadingBlank ? "\n" + body : body
            return MeetingRecord(
                id: UUID(),
                title: "Fixture",
                createdAt: date(2026, 12, 15, 9),
                passes: [MeetingTranscriptPass(locale: "en-US", seconds: 0, text: text)]
            ).segments
        }

        let now = date(2026, 12, 15, 9)
        let future = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "The product demo is on 20 December 2026 at 3pm.")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(future.count == 1, "a future date plus event wording should yield one suggestion")
        expect(
            future.first?.title == "The product demo is on 20 December 2026 at 3pm.",
            "the suggested title should be the verbatim sentence"
        )
        expect(
            future.first.map { $0.title.contains($0.dateText) } == true,
            "the date text must be a verbatim span of the sentence"
        )
        expect(
            future.first.map { $0.hasTime == CommitmentSpotter.spanHasTime($0.dateText) } == true,
            "hasTime must describe exactly the grounded date span, not the whole sentence"
        )
        expect(
            CommitmentSpotter.spanHasTime("at 3pm"),
            "a stated clock time in a span should be recognized as a time"
        )
        expect(
            !CommitmentSpotter.spanHasTime("20 December 2026"),
            "a day-only span must not be read as carrying a time"
        )

        let past = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "We had a review on 1 December 2026.")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(past.isEmpty, "a past date must not become an event suggestion")

        let undated = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "We should have a demo for the team.")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(undated.isEmpty, "an undated event mention must yield nothing, with no invented date")

        let cancelled = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "The launch on 22 December 2026 is cancelled.")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(cancelled.isEmpty, "a cancelled event must not be suggested")

        let question = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "Is the demo on 25 December 2026?")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(question.isEmpty, "a question is ambiguous and must not be suggested")

        let sameDay = CommitmentSpotter.isFuture(
            now, hasTime: false, reference: now, calendar: calendar
        )
        expect(!sameDay, "a day-only date on the same day is ambiguous and must not be future")

        let laterToday = CommitmentSpotter.isFuture(
            now.addingTimeInterval(2 * 3600),
            hasTime: true,
            reference: now,
            calendar: calendar
        )
        expect(laterToday, "a stated clock time later today is genuinely in the future")

        let clockOnly = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "The demo is at 3pm.")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(clockOnly.isEmpty, "a time without a stated day is ambiguous and must not be suggested")
        expect(CommitmentSpotter.spanHasDayCue("May 20 at 3pm"), "a date in May can support a clock time")
        expect(CommitmentSpotter.spanHasDayCue("2026-12-22 15:00"), "a numeric date can support a clock time")
        expect(!CommitmentSpotter.spanHasDayCue("at 15:00"), "a clock separator alone does not name a day")

        let commitment = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, "I'll review the deck on 20 December 2026.")]),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(commitment.isEmpty, "a commitment belongs to action items, not calendar events")

        let mandarinText = "明天下午的发布会讨论预算。"
        let mandarin = CommitmentSpotter.spotEvents(
            in: eventSegments([(0, mandarinText)], leadingBlank: true),
            referenceDate: now,
            now: now,
            calendar: calendar
        )
        expect(mandarin.count == 1, "a Mandarin future date plus an event noun should be suggested")
        expect(mandarin.first?.dateText == "明天", "the Mandarin date span should be verbatim")
        expect(mandarin.first?.hasTime == false, "an unparsed clock time must stay unset")
        expect(mandarin.first?.title == mandarinText, "the Mandarin title should be verbatim")

        // Every suggestion is grounded: the date span is inside the cited line.
        for spotted in future + mandarin {
            expect(
                spotted.segment.text.contains(spotted.dateText),
                "every event date span must occur in its cited source line"
            )
            expect(spotted.startDate != nil, "an emitted suggestion always has a resolved day")
        }

        // MARK: M7 — confirm / dismiss survive regeneration

        let madeSuggestions = EventSuggestionPlanner.suggestions(from: future + mandarin)
        expect(madeSuggestions.count == 2, "two grounded events should map to two suggestions")
        guard madeSuggestions.count == 2 else {
            report(checks: checks, failures: failures)
            return
        }
        var confirmed = madeSuggestions[0]
        confirmed.confirmed = true
        var dismissed = madeSuggestions[1]
        dismissed.dismissed = true
        let replanned = EventSuggestionPlanner.plan(
            existing: [confirmed, dismissed],
            proposed: madeSuggestions
        )
        expect(
            replanned.first { $0.id == confirmed.id }?.confirmed == true,
            "a confirmation must survive a new scan"
        )
        expect(
            replanned.first { $0.id == dismissed.id }?.dismissed == true,
            "a dismissal must survive a new scan instead of being resurrected"
        )
        expect(
            !replanned.contains { $0.id == dismissed.id && !$0.dismissed },
            "no re-scan may bring a dismissed suggestion back as live"
        )

        // MARK: Persistence shape

        let eventMeeting = MeetingRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000F001")!,
            title: "Fixture",
            createdAt: date(2026, 12, 15, 9),
            passes: [MeetingTranscriptPass(locale: "en-US", seconds: 0, text: "[0s] The demo is on 20 December 2026 at 3pm.")]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        let legacyJSON = try? encoder.encode(eventMeeting)
        let legacy = legacyJSON.flatMap { try? decoder.decode(MeetingRecord.self, from: $0) }
        expect(legacy?.calendarEventSuggestions == nil, "a meeting without suggestions should decode as nil")
        expect(
            legacyJSON.flatMap { String(data: $0, encoding: .utf8) }?.contains("calendarEventSuggestions") == false,
            "nil suggestions should encode no key at all"
        )

        var withSuggestions = eventMeeting
        withSuggestions.calendarEventSuggestions = madeSuggestions
        let encodedSuggestions = try? encoder.encode(withSuggestions)
        let roundTrip = encodedSuggestions.flatMap {
            try? decoder.decode(MeetingRecord.self, from: $0)
        }
        expect(
            roundTrip?.calendarEventSuggestions == madeSuggestions,
            "event suggestions should round-trip exactly"
        )

        let encodedRecap = try? encoder.encode(dayTwoRecap)
        let recapRoundTrip = encodedRecap.flatMap {
            try? decoder.decode(DayRecap.self, from: $0)
        }
        expect(recapRoundTrip == dayTwoRecap, "a stored recap should round-trip exactly, coverage included")

        report(checks: checks, failures: failures)
    }

    private static func report(checks: Int, failures: [String]) {
        if failures.isEmpty {
            print("check-gate3: \(checks)/\(checks) passed")
        } else {
            for failure in failures { print("FAIL: \(failure)") }
            print("check-gate3: \(checks - failures.count)/\(checks) passed")
            exit(1)
        }
    }
}
