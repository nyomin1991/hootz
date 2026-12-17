import Foundation

// Temporary A/B harness for Build 20 summaries/actions. Compiled together with
// the shipping sources (MeetingHistoryView, MemoryModels, MeetingSummary) but
// never part of the app target or shipped artifacts.
@main
struct SummaryQA {
    struct Fixture {
        let title: String
        let locale: String
        let text: String
    }

    static func run(_ fixtures: [Fixture]) async {
        for fixture in fixtures {
            let pass = MeetingTranscriptPass(locale: fixture.locale, seconds: 0, text: fixture.text)
            print("==== \(fixture.title) [\(fixture.locale)] ====")

            let summary = await MeetingSummaryQA.summarize(title: fixture.title, passes: [pass])
            print("Summary accepted=\(summary.acceptedClaimCount) rejected=\(summary.rejectedClaimCount) cited=\(summary.citedLineNumbers) issue=\(String(describing: summary.issue))")
            if let s = summary.summary { print("Summary:", s) }
            for h in summary.highlights { print("Highlight[\(h.sourceID)] (\(h.label)): \(h.text)") }

            let actions = await MeetingSummaryQA.actionItems(title: fixture.title, passes: [pass])
            print("Actions proposed=\(actions.proposedCount) rejected=\(actions.rejectedCount) kept=\(actions.items.count) issue=\(String(describing: actions.issue))")
            print("Actions repairs: citations=\(actions.repairedCitationCount) quotes=\(actions.rewrittenQuoteCount) coreRetry=\(actions.usedCoreRetry) lineFallback=\(actions.usedLineFallback)")
            print(MeetingInferenceIssue.actionItemsNotice(
                proposedCount: actions.proposedCount,
                rejectedCount: actions.rejectedCount,
                rejectionReasons: actions.rejectionReasons,
                lineCount: actions.coverage.sampledLines,
                usedLineFallback: actions.usedLineFallback
            ))
            for r in actions.rejectionReasons { print("Reject:", r) }
            for item in actions.items {
                print("Action[\(item.sourceID)] \(item.owner.map { "owner=\($0) " } ?? "")\(item.due.map { "due=\($0) " } ?? "")[\(item.displayAssignment.rawValue)] -> \(item.text)")
                print("   evidence: \"\(item.evidence)\"")
            }
        }
    }

    static func main() async {
        let fixtures = [
            Fixture(title: "English decision", locale: "en-US", text: "[1] The customer demo was originally Monday.\n[2] We moved it to Friday. Friday is the final date.\n[3] Maya will send the revised slides by Thursday."),
            Fixture(title: "Chinese decision", locale: "zh-Hans-CN", text: "[1] 原来计划周一演示。\n[2] 会议最后决定改成周五。\n[3] 小林会在周四前发修改后的幻灯片。"),
            Fixture(title: "Mixed speech", locale: "en-SG", text: "[1] We thought Monday for the launch.\n[2] 最后定周五, not Monday.\n[3] Jen will send the revised scope by Thursday."),
            Fixture(title: "No commitment", locale: "en-US", text: "[1] The meeting room has twelve microphones.\n[2] I saw the new microphones yesterday.\n[3] The room is quieter now.")
        ]
        await run(fixtures)
        print("==== Chinese fixture, forced chinese prompt ====")
        let pass = MeetingTranscriptPass(locale: "zh-Hans-CN", seconds: 0, text: fixtures[1].text)
        let summary = await MeetingSummaryQA.summarize(title: fixtures[1].title, passes: [pass], language: .chinese)
        print("Summary accepted=\(summary.acceptedClaimCount) rejected=\(summary.rejectedClaimCount) issue=\(String(describing: summary.issue))")
        if let s = summary.summary { print("Summary:", s) }
        let actions = await MeetingSummaryQA.actionItems(title: fixtures[1].title, passes: [pass], language: .chinese)
        print("Actions proposed=\(actions.proposedCount) rejected=\(actions.rejectedCount) kept=\(actions.items.count)")
        for item in actions.items {
            print("Action[\(item.sourceID)] -> \(item.text)   evidence: \"\(item.evidence)\"")
        }
    }
}