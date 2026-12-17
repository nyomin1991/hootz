import Foundation

// Standalone regression harness for CommitmentSpotter.swift — the
// deterministic, LLM-free commitment/decision spotter built on NLTagger and
// NSDataDetector. No model, no network. These checks cover:
//   - English first-person commitments → the segment's own speaker;
//   - English delegations → the detected personal name, and unknown when no
//     name is present;
//   - due dates from NSDataDetector in the sentence and in the immediate next
//     sentence;
//   - Mandarin 我来 / 你负责 / 决定 / 周五前 / 明天;
//   - the terse-item context window;
//   - no-invention: a sentence with no cue yields nothing, decisions keep an
//     unknown owner, and no owner/date is ever fabricated;
//   - decision-vs-action classification, including the "final" guard.
//
// Compile on a Mac (macOS, Foundation + NaturalLanguage only):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/CommitmentSpotter.swift \
//     prototype/ExtractiveSummarizer.swift \
//     prototype/check-spotter.swift -o /tmp/chk-spotter
//   /tmp/chk-spotter

@main
struct CheckSpotter {
    static func main() {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        // Tuesday 15 December 2026, 09:00 UTC.
        let reference = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: 15, hour: 9)
        )!
        let friday = DateComponents(year: 2026, month: 12, day: 18)
        let wednesday = DateComponents(year: 2026, month: 12, day: 16)

        func segment(
            _ text: String,
            locale: String = "en-US",
            line: Int,
            turn: String? = nil,
            label: String? = nil,
            ordinal: Int? = nil,
            name: String? = nil,
            isSelf: Bool = false
        ) -> TranscriptSegment {
            TranscriptSegment(
                id: "\(locale):\(line)",
                locale: locale,
                lineIndex: line,
                text: text,
                timestamp: nil,
                speakerTurnID: turn,
                speakerLabel: label,
                speakerOrdinal: ordinal,
                speakerName: name,
                speakerIsSelf: isSelf
            )
        }

        func spot(_ segments: [TranscriptSegment]) -> [SpottedCommitment] {
            CommitmentSpotter.spot(
                in: segments,
                referenceDate: reference,
                calendar: calendar
            )
        }

        func day(_ date: Date?) -> DateComponents? {
            guard let date else { return nil }
            return calendar.dateComponents([.year, .month, .day], from: date)
        }

        // MARK: English first-person → speaker owner

        let turn = "speaker1:en-US:0"
        let firstPerson = spot([
            segment(
                "I'll send the deck by Friday.",
                line: 0,
                turn: turn,
                label: "Speaker 1",
                ordinal: 1,
                name: "Ada",
                isSelf: true
            )
        ])
        expect(firstPerson.count == 1, "one first-person commitment is spotted")
        expect(firstPerson.first?.type == .action, "first-person commitment is an action")
        expect(firstPerson.first?.text == "I'll send the deck by Friday.",
               "spotted text is the verbatim sentence")
        expect(firstPerson.first?.owner == .speakerID(turn),
               "first-person owner is the segment's own speaker turn")
        expect(firstPerson.first?.ownerLabel == "Ada",
               "owner label uses the stored speaker name, not an invented one")
        expect(firstPerson.first?.dueDate != nil, "English due date is detected")
        expect(firstPerson.first?.dueText?.lowercased().contains("friday") == true,
               "due text is the grounded 'Friday' span")
        expect(firstPerson.first?.segmentID == "en-US:0",
               "item cites its own source segment")

        // MARK: Delegation → named owner

        let delegation = spot([
            segment(
                "Marcus, can you send the deck by Friday?",
                line: 0,
                turn: "speaker2:en-US:0",
                label: "Speaker 2"
            )
        ])
        expect(delegation.count == 1, "one delegation is spotted")
        expect(delegation.first?.owner == .named("Marcus"),
               "delegation owner is the detected personal name")
        expect(delegation.first?.dueText?.lowercased().contains("friday") == true,
               "delegation keeps its grounded due date")

        let namedObligation = spot([
            segment("Maya needs to send the report by tomorrow.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(namedObligation.first?.owner == .named("Maya"),
               "name + 'needs to' is a delegation to that name")
        expect(namedObligation.first?.dueDate != nil,
               "name + 'needs to' still gets a due date")

        let anonymousDelegation = spot([
            segment("Can you send the deck?", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(anonymousDelegation.count == 1, "a request without a name is still spotted")
        expect(anonymousDelegation.first?.owner == .unknown,
               "a nameless delegation never borrows the speaker or invents a name")
        expect(anonymousDelegation.first?.ownerLabel == nil,
               "an unknown owner has no display label")

        let unattributed = spot([
            segment("I will review the draft.", line: 0)
        ])
        expect(unattributed.first?.owner == .unknown,
               "an unattributed first-person line has no invented speaker owner")

        let letMe = spot([
            segment("Let me check the numbers.", line: 0, turn: "speaker3:en-US:0")
        ])
        expect(letMe.first?.owner == .speakerID("speaker3:en-US:0"),
               "'let me' is a first-person commitment")

        let negative = spot([
            segment("I will not send it.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(negative.isEmpty, "negated future wording is not a commitment")

        // MARK: Due date from the immediate next sentence

        let nextSentence = spot([
            segment("I'll take care of that.", line: 0, turn: "speaker1:en-US:0"),
            segment("Friday works.", line: 1, turn: "speaker1:en-US:0")
        ])
        expect(nextSentence.count == 1,
               "only the commitment line is spotted, not the bare date line")
        expect(nextSentence.first?.text == "I'll take care of that.",
               "next-sentence date does not rewrite the cited text")
        expect(nextSentence.first?.dueDate != nil,
               "a due date in the immediate next sentence is attached")
        expect(nextSentence.first?.dueText?.lowercased().contains("friday") == true,
               "next-sentence due text is grounded in that sentence")

        // MARK: Terse-item context window

        let terse = spot([
            segment("The pricing sheet still has the old numbers.", line: 0, turn: "speaker2:en-US:0"),
            segment("I'll take care of that by Friday.", line: 1, turn: "speaker1:en-US:0")
        ])
        expect(terse.count == 1, "the terse commitment is the only spot")
        expect(terse.first?.context?.contains("pricing sheet") == true,
               "terse item carries the preceding sentence as context")
        expect(terse.first?.text == "I'll take care of that by Friday.",
               "context never replaces the verbatim item text")
        expect(terse.first?.segmentID == "en-US:1",
               "context does not change the cited line")

        let nonTerse = spot([
            segment("The pricing sheet still has the old numbers.", line: 0, turn: "speaker2:en-US:0"),
            segment(
                "I'll rewrite the entire pricing sheet and send copies to every regional manager by Friday.",
                line: 1,
                turn: "speaker1:en-US:0"
            )
        ])
        expect(nonTerse.first?.context == nil,
               "a self-contained long sentence gets no context window")

        // MARK: Mandarin

        let mandarinFirstPerson = spot([
            segment("我来准备周五的报价单。", locale: "zh-CN", line: 0,
                    turn: "speaker1:zh-CN:0", label: "Speaker 1", ordinal: 1)
        ])
        expect(mandarinFirstPerson.count == 1, "Mandarin 我来 is a commitment")
        expect(mandarinFirstPerson.first?.type == .action, "Mandarin 我来 is an action")
        expect(mandarinFirstPerson.first?.owner == .speakerID("speaker1:zh-CN:0"),
               "Mandarin first-person owner is the segment's speaker")
        expect(day(mandarinFirstPerson.first?.dueDate) == friday,
               "Mandarin 周五 resolves to the coming Friday")
        expect(mandarinFirstPerson.first?.dueText == "周五",
               "Mandarin due text is the verbatim 周五 span")

        let mandarinDelegation = spot([
            segment("小王，你来负责这件事，周五前给我。", locale: "zh-CN", line: 0,
                    turn: "speaker2:zh-CN:0", label: "Speaker 2", ordinal: 2)
        ])
        expect(mandarinDelegation.count == 1, "Mandarin 你来 is a delegation")
        expect(mandarinDelegation.first?.owner == .named("小王"),
               "Mandarin vocative name becomes the delegation owner")
        expect(day(mandarinDelegation.first?.dueDate) == friday,
               "Mandarin 周五前 resolves to the coming Friday")
        expect(mandarinDelegation.first?.dueText == "周五",
               "Mandarin 周五前 keeps the verbatim 周五 due span")

        let mandarinUnknownDelegation = spot([
            segment("你负责这件事。", locale: "zh-CN", line: 0, turn: "speaker1:zh-CN:0")
        ])
        expect(mandarinUnknownDelegation.first?.type == .action,
               "Mandarin 你负责 is an action candidate")
        expect(mandarinUnknownDelegation.first?.owner == .unknown,
               "Mandarin 你负责 without a name invents no owner")

        let mandarinDecision = spot([
            segment("我们决定用 Postgres。", locale: "zh-CN", line: 0, turn: "speaker1:zh-CN:0")
        ])
        expect(mandarinDecision.count == 1, "Mandarin 决定 is spotted")
        expect(mandarinDecision.first?.type == .decision, "Mandarin 决定 is a decision")
        expect(mandarinDecision.first?.owner == .unknown,
               "a decision has no individual owner")

        let mandarinSettled = spot([
            segment("这个方案定了。", locale: "zh-CN", line: 0, turn: "speaker2:zh-CN:0")
        ])
        expect(mandarinSettled.first?.type == .decision, "Mandarin 定了 is a decision")

        let mandarinTomorrow = spot([
            segment("明天我来发邮件。", locale: "zh-CN", line: 0,
                    turn: "speaker1:zh-CN:0", label: "Speaker 1", ordinal: 1)
        ])
        expect(mandarinTomorrow.first?.owner == .speakerID("speaker1:zh-CN:0"),
               "Mandarin 我来 with 明天 keeps the speaker owner")
        expect(day(mandarinTomorrow.first?.dueDate) == wednesday,
               "Mandarin 明天 resolves to the next day")
        expect(mandarinTomorrow.first?.dueText == "明天",
               "Mandarin 明天 due text is verbatim")

        let dateWithoutCommitment = spot([
            segment("周五前把报告发给我。", locale: "zh-CN", line: 0, turn: "speaker1:zh-CN:0")
        ])
        expect(dateWithoutCommitment.isEmpty,
               "a deadline with no commitment cue yields nothing")

        // MARK: No invention / no cue

        let noCue = spot([
            segment("The build finished yesterday.", line: 0, turn: "speaker1:en-US:0"),
            segment("We talked about the weather.", line: 1, turn: "speaker2:en-US:0")
        ])
        expect(noCue.isEmpty, "sentences without a cue produce no items")

        let declaration = spot([
            segment("The final draft is ready.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(declaration.isEmpty,
               "bare 'final' in a non-decision phrase is not a decision")

        // MARK: Decision vs action classification

        let englishDecision = spot([
            segment("We decided to go with Postgres.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(englishDecision.first?.type == .decision, "English 'decided' is a decision")
        expect(englishDecision.first?.owner == .unknown,
               "the speaker who voiced a decision is not its owner")

        let englishSettled = spot([
            segment("We're going with Postgres, and that's final.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(englishSettled.first?.type == .decision,
               "we're going with / that's final is a decision")

        let englishAction = spot([
            segment("I'll go with Postgres.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(englishAction.first?.type == .action,
               "the same words in first person stay an action")

        // MARK: Determinism and sentence splitting

        let mixed = [
            segment("We decided to go with Postgres.", line: 0, turn: "speaker1:en-US:0"),
            segment("I'll send the deck by Friday.", line: 1, turn: "speaker1:en-US:0"),
            segment("小王，你来负责这件事，周五前给我。", locale: "zh-CN", line: 0,
                    turn: "speaker2:zh-CN:0")
        ]
        let firstRun = spot(mixed)
        let secondRun = spot(mixed)
        expect(firstRun == secondRun, "spotting is deterministic across runs")
        expect(firstRun.count == 3, "one item per cue-bearing sentence")

        let multiSentence = spot([
            segment("Okay. I'll send it. Thanks.", line: 0, turn: "speaker1:en-US:0")
        ])
        expect(multiSentence.count == 1, "only the cue-bearing sentence is spotted")
        expect(multiSentence.first?.text == "I'll send it.",
               "the spotted sentence is the verbatim middle sentence")
        expect(multiSentence.first?.context == "Okay. I'll send it.",
               "a terse item inside one line uses the preceding sentence as context")

        let abbreviation = CommitmentSpotter.splitIntoSentences(
            "Mr. Tan will review it. I'll send the notes."
        )
        expect(abbreviation.count == 2,
               "a period after an abbreviation does not split a sentence")

        let decimal = CommitmentSpotter.splitIntoSentences(
            "The batch is 3.5 seconds. I'll check it."
        )
        expect(decimal.count == 2, "a decimal point does not split a sentence")

        for failure in failures { print("FAIL: \(failure)") }
        print("Spotter checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Cue tables, owner/date grounding, context windows, Mandarin signals, and no-invention rules are intact.")
            exit(0)
        }
        exit(1)
    }
}
