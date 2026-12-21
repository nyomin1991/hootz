import Foundation

// Calendar-event suggestions (Gate 3, M7). Deterministic, model-free, and
// suggestions only: nothing is written to Calendar, and no event is ever
// confirmed on the founder's behalf.
//
// Why this lives beside the commitment spotter: the hard part of "add this to
// my calendar" is not the event word, it is knowing *when*. `CommitmentSpotter`
// already resolves a grounded date span with `NSDataDetector` (English) and a
// literal Mandarin relative-date table, and it already refuses to guess. This
// file reuses exactly that date evidence and adds the event classification:
//
//   explicit future date  AND  event-like wording  →  one suggestion
//   anything else                                  →  nothing
//
// Design boundaries (deliberate):
// - Verbatim by construction: `title` is the stored sentence, `dateText` is the
//   exact span the date was read from, and `sourceText`/`sourceID` cite the
//   stored line. A suggestion never rephrases or invents a date or a time.
// - Unknown time stays unset. `hasTime` is false when the span carried no
//   clock time, and `startDate` then means "that day", not a made-up hour.
// - Past and ambiguous are dropped. A day-only date must be strictly after the
//   reference day; a time-of-day date must be strictly in the future. A
//   question ("Is the demo on Friday?") and a cancelled or postponed event
//   ("the launch on Friday is cancelled") yield nothing — a reviewable
//   suggestion is better than a false calendar entry.
// - Commitments and decisions are not events. "I'll review the deck by Friday"
//   is an action item (`CommitmentSpotter`), not a calendar event, so anything
//   the commitment classifier already claims is left to it.
// - User choices survive regeneration: `confirm`/`dismiss` are stored on the
//   suggestion, and `EventSuggestionPlanner.plan` keeps both across a new pass.
//   Dismissal is a flag (not a delete) so a re-scan cannot resurrect a rejected
//   suggestion.

// MARK: - Spotter output

/// One calendar-worthy sentence found in a stored transcript. Not persisted:
/// the app maps it to `CalendarEventSuggestion`, which adds the founder's
/// confirm/dismiss state.
struct SpottedEvent: Identifiable, Equatable, Sendable {
    /// Stable for a stored transcript: derived from the cited segment id and
    /// the sentence ordinal, the same identity convention as spotted
    /// commitments.
    let id: String
    /// The stored sentence, verbatim. Trimmed of outer whitespace only.
    let title: String
    /// The exact date span the suggestion was read from ("next Friday",
    /// "周五"), verbatim from `title`.
    let dateText: String
    /// The resolved date. The day is grounded in `dateText`; the clock time is
    /// only present when `hasTime` is true.
    let startDate: Date?
    /// Whether `dateText` carried a clock time. False ⇒ treat as all-day and
    /// leave the time unset.
    let hasTime: Bool
    let segment: TranscriptSegment
    let sentenceIndex: Int

    var segmentID: String { segment.id }
}

// MARK: - Spotter

extension CommitmentSpotter {
    /// Event nouns/phrases. English matches whole tokens; Mandarin matches
    /// substrings because no Chinese word segmenter is available on-device.
    /// This is deliberately a noun list: "we should review the API" is a
    /// discussion, not an event, and only a dated event sentence can qualify.
    static let englishEventCues = [
        "meeting", "demo", "demonstration", "launch", "review", "standup",
        "stand-up", "kickoff", "kick-off", "interview", "workshop",
        "presentation", "briefing", "retro", "retrospective", "release",
        "conference", "webinar", "training", "onboarding", "walkthrough",
        "sync", "check-in", "town hall", "offsite", "appointment"
    ]

    /// The founder's Mandarin event forms plus close synonyms.
    static let mandarinEventCues = [
        "会议", "演示", "评审", "上线", "发布会", "面试", "培训",
        "汇报", "讨论会", "评审会", "启动会", "例会", "研讨会", "分享会"
    ]

    /// An event that was called off is not a calendar entry. Postponement also
    /// needs a human decision about the new date, so it is dropped too.
    static let eventBlockingCues = [
        "cancelled", "canceled", "cancel", "postponed", "postpone",
        "called off", "no longer", "取消", "推迟", "延期", "取消掉"
    ]

    /// Question openers. "Is the demo on Friday?" is not an event statement.
    static let eventQuestionCues = [
        "is ", "are ", "was ", "were ", "will ", "would ", "should ",
        "when ", "what ", "where ", "who ", "do we", "did we", "can we",
        "could we", "shall we"
    ]

    /// Spots calendar-event candidates in timeline order. Deterministic for a
    /// given input, reference date, "now" and calendar.
    ///
    /// - Parameters:
    ///   - referenceDate: when the words were spoken (the meeting's
    ///     occurrence), used to resolve Mandarin relative dates. English dates
    ///     are resolved by `NSDataDetector` against the system clock and are
    ///     never re-anchored here.
    ///   - now: the instant the future test is measured against, so a date
    ///     that has since passed is not offered as an upcoming event.
    ///   - calendar: calendar used for day boundaries and weekday math.
    static func spotEvents(
        in segments: [TranscriptSegment],
        referenceDate: Date = Date(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [SpottedEvent] {
        var sentences: [LocatedSentence] = []
        for segment in segments {
            for (index, text) in splitIntoSentences(segment.text).enumerated() {
                sentences.append(LocatedSentence(segment: segment, index: index, text: text))
            }
        }

        var results: [SpottedEvent] = []
        for sentence in sentences {
            let lower = normalized(sentence.text)
            guard !lower.isEmpty else { continue }
            guard isEventSentence(lower, text: sentence.text) else { continue }

            // Commitments and decisions belong to the action-item surface.
            if isDecision(lower) || hasCommitmentCue(lower, text: sentence.text) {
                continue
            }

            guard let date = detectedDate(
                in: sentence.text,
                reference: referenceDate,
                calendar: calendar
            ) else { continue }
            let hasTime = spanHasTime(date.text)
            // The detector may roll a bare clock time onto another day using
            // the system clock. Only the spoken span can establish a day.
            if hasTime, !spanHasDayCue(date.text) {
                continue
            }
            guard isFuture(date.date, hasTime: hasTime, reference: now, calendar: calendar)
            else { continue }

            results.append(SpottedEvent(
                id: "event:\(sentence.segment.id):\(sentence.index)",
                title: sentence.text,
                dateText: date.text,
                startDate: date.date,
                hasTime: hasTime,
                segment: sentence.segment,
                sentenceIndex: sentence.index
            ))
        }
        return results
    }

    /// Event-like wording and no blocker. A cancelled, postponed or questioned
    /// sentence is not a suggestion.
    static func isEventSentence(_ lower: String, text: String) -> Bool {
        guard containsAny(lower, englishEventCues) || containsAny(lower, mandarinEventCues) else {
            return false
        }
        return canStateScheduledEvent(lower, text: text)
    }

    static func canStateScheduledEvent(_ lower: String, text: String) -> Bool {
        if containsAny(lower, eventBlockingCues) { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("?") || trimmed.hasSuffix("？") { return false }
        // A sentence-initial interrogative is a question even when the
        // recognizer dropped the final mark ("Is the demo on Friday").
        let leading = lower.trimmingCharacters(in: .whitespacesAndNewlines)
        for cue in eventQuestionCues where leading.hasPrefix(cue) { return false }
        return true
    }

    /// Whether a date span named a clock time. Only the span is inspected, so a
    /// day word alone never implies an hour.
    static func spanHasTime(_ span: String) -> Bool {
        let lower = normalized(span)
        if lower.contains(":") { return true }
        // "3pm", "3 pm" — the token matcher cannot see "pm" after a digit.
        if lower.range(of: "[0-9]\\s*(am|pm)", options: .regularExpression) != nil {
            return true
        }
        if containsAny(lower, ["am", "pm", "a.m", "p.m", "noon", "midnight"]) {
            return true
        }
        return lower.contains("点") || lower.contains("時") || lower.contains("时")
    }

    /// Whether a date span named a day at all (a weekday, a month, a relative
    /// day word or a Han day marker). Used only to reject a bare clock time.
    static func spanHasDayCue(_ span: String) -> Bool {
        let lower = normalized(span)
        let latin = [
            "today", "tomorrow", "tonight", "yesterday", "next", "this", "coming",
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "mon", "tue", "wed", "thu", "fri", "sat", "sun",
            "january", "february", "march", "april", "may", "june", "july",
            "august", "september", "october", "november", "december",
            "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sept", "sep", "oct", "nov", "dec"
        ]
        if containsAny(lower, latin) { return true }
        if containsAny(lower, ["今天", "明天", "后天", "後天", "昨天", "周", "週", "星期", "月", "日", "号", "號"]) {
            return true
        }
        return lower.range(of: #"\b[0-9]{1,4}[-/][0-9]{1,2}(?:[-/][0-9]{1,4})?\b"#, options: .regularExpression) != nil
    }

    /// Re-anchor common spoken English relative days to the recording. The
    /// system detector interprets them relative to the time of the scan.
    static func spokenEventDate(
        _ span: String, recordedAt: Date, calendar: Calendar
    ) -> (date: Date?, hasTime: Bool) {
        let detected = detectedDate(in: span, reference: recordedAt, calendar: calendar)
        let hasTime = detected.map { spanHasTime($0.text) } ?? false
        let lower = normalized(span)
        let weekdayNames = [
            "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"
        ]
        let relativeWeekday = !containsAny(lower, [
            "january", "february", "march", "april", "may", "june", "july",
            "august", "september", "october", "november", "december"
        ])
        let dayOffset: Int?
        if containsAny(lower, ["tomorrow"]) {
            dayOffset = 1
        } else if containsAny(lower, ["today", "tonight"]) {
            dayOffset = 0
        } else if containsAny(lower, ["yesterday"]) {
            dayOffset = -1
        } else if relativeWeekday, let weekday = weekdayNames.firstIndex(where: { containsAny(lower, [$0]) }) {
            let recordedWeekday = calendar.component(.weekday, from: recordedAt)
            let daysAhead = (weekday + 1 - recordedWeekday + 7) % 7
            if containsAny(lower, ["last"]) {
                dayOffset = daysAhead - 7
            } else {
                dayOffset = daysAhead == 0 && containsAny(lower, ["next"]) ? 7 : daysAhead
            }
        } else {
            dayOffset = nil
        }
        guard let dayOffset else { return (detected?.date, hasTime) }
        let day = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: recordedAt))
        guard hasTime, let detected, let day else { return (day, false) }
        let clock = calendar.dateComponents([.hour, .minute, .second], from: detected.date)
        return (calendar.date(
            bySettingHour: clock.hour ?? 0, minute: clock.minute ?? 0, second: clock.second ?? 0, of: day
        ), true)
    }

    /// Strictly-future test that respects what the evidence actually said.
    /// A clock time must be in the future; a bare day must be a later local
    /// day (so "today" and a past weekday never become an event).
    static func isFuture(
        _ date: Date,
        hasTime: Bool,
        reference: Date,
        calendar: Calendar
    ) -> Bool {
        if hasTime { return date > reference }
        guard let dateDay = calendar.dateInterval(of: .day, for: date)?.start,
              let referenceDay = calendar.dateInterval(of: .day, for: reference)?.start
        else { return false }
        return dateDay > referenceDay
    }
}

// MARK: - Planner

enum EventSuggestionPlanner {
    /// Bound per meeting so one dense planning session cannot produce an
    /// unusable list.
    static let maximumItems = 8

    /// Grounded suggestions from spotted events, in timeline order.
    static func suggestions(from spotted: [SpottedEvent]) -> [CalendarEventSuggestion] {
        var result: [CalendarEventSuggestion] = []
        var seen = Set<String>()
        for event in spotted {
            let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let dateText = event.dateText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !dateText.isEmpty else { continue }
            guard !seen.contains(event.id) else { continue }
            seen.insert(event.id)
            result.append(CalendarEventSuggestion(
                id: event.id,
                title: title,
                dateText: dateText,
                startDate: event.startDate,
                hasTime: event.hasTime,
                sourceID: event.segment.id,
                sourceText: event.segment.text
            ))
            if result.count >= maximumItems { break }
        }
        return result
    }

    /// Merges a fresh pass into storage without losing a founder decision.
    /// A confirmed or dismissed suggestion keeps its state by stable id; a new
    /// candidate is added as an unconfirmed suggestion. Confirmed suggestions
    /// that the new pass no longer finds are kept (a corrected line may have
    /// stopped qualifying, but the founder's confirmation is not silently
    /// withdrawn); dismissed ones are not retained, since they are only noise.
    static func plan(
        existing: [CalendarEventSuggestion],
        proposed: [CalendarEventSuggestion]
    ) -> [CalendarEventSuggestion] {
        var existingByID: [String: CalendarEventSuggestion] = [:]
        for item in existing { existingByID[item.id] = item }

        var result: [CalendarEventSuggestion] = []
        var used = Set<String>()
        for candidate in proposed {
            guard !used.contains(candidate.id) else { continue }
            used.insert(candidate.id)
            if let stored = existingByID[candidate.id] {
                // Preserve the founder's choice and reassign the fresh,
                // still-grounded evidence.
                var merged = candidate
                merged.confirmed = stored.confirmed
                merged.dismissed = stored.dismissed
                result.append(merged)
            } else {
                result.append(candidate)
            }
        }
        for stored in existing where (stored.confirmed || stored.dismissed) && !used.contains(stored.id) {
            result.append(stored)
        }
        var remaining = max(0, maximumItems - result.filter(\.confirmed).count)
        return result.filter {
            if $0.confirmed || $0.dismissed { return true }
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
    }
}
