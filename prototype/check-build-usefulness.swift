import Foundation

// Reusable, deterministic, host-scale QC harness for synthetic one-hour
// meeting notes at 10, 100, and 500 meetings.
//
// Everything in the generated fixture is invented for testing: fictional
// projects, work-item codes, people, colors, and meeting talk. No real data,
// audio, or personal information is used.
//
// What this harness exercises (Foundation-only, deterministic, no model):
//   - Fixture shape and realism at every meeting: one-hour timestamps
//     (first near 0s, last near 3540-3585s), 23 transcript lines, seeded
//     English/Mandarin mix and distractors, a middle proposal, a late
//     initial decision followed by a later corrected decision, an explicit
//     owner with a grounded deadline, and one short linked NoteRecord.
//   - SearchSnapshot / MemorySearch retrieval, AskEvidence round-trip,
//     citation parsing, and evidence staleness after edit/delete.
//   - DayRecapPlanner refresh/reuse counts: first build, idempotent reuse,
//     single-day rebuild after one edit, and removal after the day's source
//     is deleted.
//   - ExtractiveSummarizer + LexicalEmbedder verbatim/deterministic output,
//     and CommitmentSpotter / SpottedActionItemPlanner grounding on a
//     deterministic sample of meetings at each scale.
//   - Notes/transcript separation: note-only search, source filters, hit
//     shape, and exclusion of notes from Ask evidence and prompts.
//
// What this harness does NOT exercise (and therefore never claims):
//   - LLM usefulness, faithfulness, tone, latency, or memory: no
//     FoundationModels, Qwen, or other language model is called. Deterministic
//     retrieval/evidence checks are not evidence of LLM answer quality.
//   - Audio capture, speech recognition, UI rendering, persistence stores,
//     packaged-app/simulator execution, or any real user library.
//   - Per-meeting retrieval/citation/staleness/spotter/extractive checks run
//     on a deterministic sample (all 10 meetings at count 10; 12 sampled
//     meetings at counts 100 and 500). Structural checks, JSON round-trip,
//     note links, and DayRecap refreshes cover every meeting at each scale.
//
// Fixed simulator/OCR contract (identical at counts 10, 100, and 500):
//   Transcript route: query "marigold launch"
//     -> unique expected meeting title "Marigold launch review"
//        (every matching hit is a transcript hit from that one meeting).
//   Notes route:      query "saffron follow-up"
//     -> unique expected note title "Saffron follow-up"
//        (exactly one note hit; segmentID and locale are nil; the linked
//         meeting transcript does not contain "saffron" or "follow-up").
//   Missing evidence: query "obsidian telemetry" -> zero hits.
//   Legacy store JSON emitted by --write-fixture: {"meetings":[...],"notes":[...]}
//   Each meeting has one short, realistic, linked NoteRecord (summary /
//   decision / action style). No expected query string or answer key is
//   embedded in any note; random notes do not contain the note-only marker.
//   The only artificial note-only marker is the fixed "Saffron follow-up"
//   note required for the note-search contract. Work-item codes such as
//   "KST-014" are fictional scenario references in transcripts, not answers.
//
// Compile and run as a standalone macOS command-line harness with Xcode 27
// (no app target, no network, and no model call is made; MeetingHistoryView.swift
// is compiled only for its shared record types, including its SwiftUI imports):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/DownstreamModels.swift prototype/MemorySearch.swift \
//     prototype/SearchDate.swift prototype/MeetingMemories.swift \
//     prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/LexicalEmbedder.swift \
//     prototype/DayRecap.swift prototype/check-build-usefulness.swift \
//     -o /tmp/hootz-check-build-usefulness
//   /tmp/hootz-check-build-usefulness
//
// Run only selected scales:
//   /tmp/hootz-check-build-usefulness --count 10 --count 500
//
// Emit a disposable legacy-store fixture for a simulator suite (then verify
// the written JSON round-trip and both fixed search routes):
//   /tmp/hootz-check-build-usefulness --write-fixture /tmp/hootz-fixture-500.json --count 500

// MARK: - Contract

enum BUQContract {
    static let allowedCounts = [10, 100, 500]
    static let transcriptQuery = "marigold launch"
    static let expectedMeetingTitle = "Marigold launch review"
    static let noteQuery = "saffron follow-up"
    static let expectedNoteTitle = "Saffron follow-up"
    static let missingQuery = "obsidian telemetry"
    static let sentinelPhraseLineCount = 5
    static let linesPerMeeting = 23
    static let meetingsPerDay = 6
    static let maxSamplesPerScale = 12

    static let sentinelTicket = "MGL-001"
    static let sentinelProposalKeyword = "proposal"
    static let sentinelInitialColor = "cobalt"
    static let sentinelFinalColor = "amber"
    static let sentinelRumorColor = "coral"
    static let sentinelOwner = "Maya"
    static let sentinelEditedCorrection =
        "Correction: we decided to use the ivory packaging for the Marigold launch instead of cobalt."
    static let sentinelNoteBody =
        "Saffron follow-up: the team first chose cobalt packaging, then switched to amber for the review. "
        + "Action: publish the dry-run plan before Friday."

    static let slotBases: [Double] = [
        0, 120, 280, 450, 620, 800, 980, 1160, 1340, 1490, 1640, 1800,
        1960, 2120, 2300, 2460, 2630, 2800, 2960, 3060, 3200, 3390, 3540
    ]
    static let slotRumor = 4
    static let slotProposal = 10
    static let slotOwner = 14
    static let slotInitialDecision = 19
    static let slotCorrection = 21
    static let slotClosing = 22

    // Words reserved for the fixed contract queries. Random meetings and notes
    // never contain them, so the fixed queries stay unique at every scale.
    static let reservedWords = [
        "marigold", "launch", "saffron", "follow-up",
        "obsidian", "telemetry", "ghost", "phantom"
    ]

    static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
}

// MARK: - Small deterministic PRNG

struct BUQRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func int(_ upper: Int) -> Int {
        guard upper > 0 else { return 0 }
        return Int(next() % UInt64(upper))
    }

    mutating func shuffle<T>(_ values: inout [T]) {
        guard values.count > 1 else { return }
        for index in stride(from: values.count - 1, through: 1, by: -1) {
            let other = int(index + 1)
            if index != other { values.swapAt(index, other) }
        }
    }
}

// MARK: - Fixture metadata

enum BUQLanguageProfile: String {
    case englishDominant
    case chineseDominant
    case codeSwitched
}

struct BUQCase {
    let index: Int
    let meeting: MeetingRecord
    let note: NoteRecord
    let ticket: String
    let profile: BUQLanguageProfile
    let locale: String
    let proposalKeyword: String
    let initialColor: String
    let finalColor: String
    let rumorColor: String
    let ownerName: String
    let actionIsEnglish: Bool
    let proposalSegmentID: String
    let correctionSegmentID: String
    let initialDecisionSegmentID: String
    let ownerSegmentID: String
    let rumorSegmentID: String
    let proposalQuery: String
    let correctionQuery: String
    let rumorQuery: String
    let ownerQuery: String
    let mixedNoteQuery: String
    let missingQuery: String
}

struct BUQFixture {
    let count: Int
    let cases: [BUQCase]

    var meetings: [MeetingRecord] { cases.map(\.meeting) }
    var notes: [NoteRecord] { cases.map(\.note) }
}

struct BUQStoreFixture: Codable {
    var meetings: [MeetingRecord]
    var notes: [NoteRecord]
}

struct BUQTemplateContext {
    let project: String
    let ticket: String
    let initialColor: String
    let finalColor: String
    let rumorColor: String
    let ownerName: String
    let topicEn: String
    let topicZh: String
    let topic2En: String
    let topic2Zh: String
    let weekNumber: Int
    let metricA: Int
    let yieldPercent: Int
    let delta: Int
    let oldForecast: Int
    let currentForecast: Int
}

// MARK: - Deterministic fixture generator

enum BUQGenerator {
    static let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        value.locale = Locale(identifier: "en_US_POSIX")
        value.firstWeekday = 2
        return value
    }()

    static let baseDate: Date = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value.date(from: DateComponents(year: 2026, month: 9, day: 7, hour: 0, minute: 0))!
    }()

    static let projects: [(name: String, code: String)] = [
        ("Kestrel", "KST"), ("Marlin", "MRL"), ("Aurora", "AUR"), ("Bramble", "BRM"),
        ("Lantern", "LNT"), ("Quartz", "QTZ"), ("Heron", "HRN"), ("Tamarind", "TMR"),
        ("Vesper", "VSP"), ("Juniper", "JNP"), ("Cinder", "CND"), ("Wren", "WRN"),
        ("Otter", "OTR"), ("Basalt", "BSL"), ("Cedar", "CDR"), ("Fennel", "FNL"),
        ("Garnet", "GRN"), ("Harbor", "HBR"), ("Iris", "IRS"), ("Jasper", "JSP"),
        ("Kelvin", "KLV"), ("Lumen", "LMN"), ("Maple", "MPL"), ("Nectar", "NCT")
    ]

    static let scenarios = [
        "packaging sync", "vendor review", "pricing workshop", "capacity planning",
        "quality check-in", "roadmap review", "supplier call", "logistics sync",
        "design critique", "budget review"
    ]

    static let colors = [
        "cobalt", "amber", "crimson", "ivory", "slate", "olive", "coral", "indigo",
        "pewter", "ochre", "teal", "plum", "linen", "bronze", "moss", "rust"
    ]

    static let topicsEN = ["supplier", "freight", "tooling", "training", "storage", "labeling"]
    static let topicsZH = ["供应商", "运费", "模具", "培训", "仓储", "标签"]
    static let englishOwners = ["Maya", "Devon", "Priya", "Tom", "Grace", "Arjun", "Sofia", "Noah"]
    static let chineseOwners = ["林伟", "陈静", "王磊", "赵敏"]

    static let sentinelTexts: [String] = [
        "Opening the Marigold launch review; everyone is here and the deck is ready.",
        "Agenda for today: the Marigold launch packaging, cost numbers, and the owner update.",
        "The project status is steady; the line trial finished at 92 percent yield this morning.",
        "The current batch ran 48 units per hour, which is close to the weekly target.",
        "Rumor check for MGL-001: we will not use coral packaging; that color was only last quarter's sample.",
        "Last time the team flagged the supplier risk, and the mitigation is still on track.",
        "Design shared an updated artwork proof, and the printer returned comments this afternoon.",
        "The open question is whether the second line can absorb the extra volume in week 3.",
        "Operations prefers a smaller first batch so the warehouse has time to adjust the layout.",
        "The cost sheet shows a difference of 7 cents per unit between the two suppliers.",
        "Proposal: test the MGL-001 route with the cobalt packaging before the full Marigold launch.",
        "Sales thinks the new look fits the holiday shelf better than the plain box.",
        "Storage space is tight, so the team can hold only forty boxes until next month.",
        "The old forecast mentioned 94 units, but the current plan is 49 units for this phase.",
        "Maya needs to publish the MGL-001 checklist by December 18, 2026.",
        "Quality ran the drop test twice and logged no cracks in either run.",
        "Customer support asked for a short note about the labeling change before the weekend.",
        "Finance will share the updated margin sheet with the leads after the pilot review.",
        "We reviewed both packaging options and the cost sheet, and the team is ready to settle it at the end.",
        "We decided to use the cobalt packaging for the Marigold launch and the MGL-001 rollout.",
        "Finance confirmed the numbers on the slide and the freight estimate is unchanged.",
        "Correction: we decided to use the amber packaging for the MGL-001 rollout and the Marigold launch instead of cobalt.",
        "Thanks everyone, see you at the next sync."
    ]

    static func padded(_ value: Int, width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    static func uuidString(prefix: String, index: Int) -> String {
        prefix + padded(index + 1, width: 12)
    }

    static func stamp(_ seconds: Double) -> String {
        let tenths = Int((seconds * 10).rounded())
        return "\(tenths / 10).\(tenths % 10)"
    }

    static func jitter(for slot: Int, rng: inout BUQRandom) -> Double {
        switch slot {
        case 0:
            return Double(rng.int(4))                    // 0...3
        case 10, 14, 19, 21:                             // proposal, owner, initial, correction
            return Double(-30 + rng.int(61))             // -30...30
        case 22:                                         // closing
            return Double(rng.int(46))                   // 0...45
        default:
            return Double(-20 + rng.int(41))             // -20...20
        }
    }

    static func make(count: Int) -> BUQFixture {
        var cases: [BUQCase] = []
        cases.reserveCapacity(count)
        for index in 0..<count {
            cases.append(makeCase(index: index))
        }
        return BUQFixture(count: count, cases: cases)
    }

    static func makeSentinel() -> BUQCase {
        let locale = "en-US"
        let ticket = BUQContract.sentinelTicket
        precondition(sentinelTexts.count == BUQContract.linesPerMeeting)
        let lines = sentinelTexts.enumerated().map { slot, text in
            "[\(stamp(BUQContract.slotBases[slot]))s] \(text)"
        }
        let pass = MeetingTranscriptPass(
            locale: locale,
            seconds: 3595,
            text: lines.joined(separator: "\n")
        )
        let createdAt = baseDate.addingTimeInterval(10 * 3_600)
        let meetingID = UUID(uuidString: uuidString(prefix: "A11CE000-0000-4000-8000-", index: 0))!
        let meeting = MeetingRecord(
            id: meetingID,
            title: BUQContract.expectedMeetingTitle,
            createdAt: createdAt,
            passes: [pass]
        )
        let noteID = UUID(uuidString: uuidString(prefix: "B0B00000-0000-4000-8000-", index: 0))!
        let note = NoteRecord(
            id: noteID,
            title: BUQContract.expectedNoteTitle,
            body: BUQContract.sentinelNoteBody,
            modifiedAt: createdAt.addingTimeInterval(4_000),
            links: [MemoryLink(kind: .meeting, id: meetingID)]
        )
        return BUQCase(
            index: 0,
            meeting: meeting,
            note: note,
            ticket: ticket,
            profile: .englishDominant,
            locale: locale,
            proposalKeyword: BUQContract.sentinelProposalKeyword,
            initialColor: BUQContract.sentinelInitialColor,
            finalColor: BUQContract.sentinelFinalColor,
            rumorColor: BUQContract.sentinelRumorColor,
            ownerName: BUQContract.sentinelOwner,
            actionIsEnglish: true,
            proposalSegmentID: "\(locale):\(BUQContract.slotProposal)",
            correctionSegmentID: "\(locale):\(BUQContract.slotCorrection)",
            initialDecisionSegmentID: "\(locale):\(BUQContract.slotInitialDecision)",
            ownerSegmentID: "\(locale):\(BUQContract.slotOwner)",
            rumorSegmentID: "\(locale):\(BUQContract.slotRumor)",
            proposalQuery: "\(ticket) proposal",
            correctionQuery: "\(ticket) amber",
            rumorQuery: "\(ticket) coral",
            ownerQuery: "\(ticket) checklist",
            mixedNoteQuery: "cobalt amber",
            missingQuery: "ghost000 phantom"
        )
    }

    static func makeCase(index: Int) -> BUQCase {
        if index == 0 { return makeSentinel() }

        var rng = BUQRandom(seed: 0xC0FFEE_0000_0000 &+ (UInt64(index) &* 0x9E37_79B9_7F4A_7C15))
        let profiles: [BUQLanguageProfile] = [.englishDominant, .chineseDominant, .codeSwitched]
        let profile = profiles[(index - 1) % profiles.count]
        let project = projects[rng.int(projects.count)]
        let scenario = scenarios[rng.int(scenarios.count)]
        let ticket = "\(project.code)-\(padded(index + 1, width: 3))"

        var colorDeck = colors
        rng.shuffle(&colorDeck)
        let initialColor = colorDeck[0]
        let finalColor = colorDeck[1]
        let rumorColor = colorDeck[2]

        let targetEnglish: Int
        switch profile {
        case .englishDominant: targetEnglish = 16
        case .chineseDominant: targetEnglish = 7
        case .codeSwitched: targetEnglish = 12
        }
        var englishFlags = Array(repeating: true, count: targetEnglish)
            + Array(repeating: false, count: BUQContract.linesPerMeeting - targetEnglish)
        rng.shuffle(&englishFlags)

        let actionIsEnglish = englishFlags[BUQContract.slotOwner]
        let ownerName = actionIsEnglish
            ? englishOwners[rng.int(englishOwners.count)]
            : chineseOwners[rng.int(chineseOwners.count)]

        let topicAIndex = rng.int(topicsEN.count)
        var topicBIndex = rng.int(topicsEN.count)
        if topicBIndex == topicAIndex { topicBIndex = (topicAIndex + 1) % topicsEN.count }
        let oldForecast = 80 + rng.int(60)
        var currentForecast = 40 + rng.int(30)
        if currentForecast == oldForecast { currentForecast += 7 }
        let context = BUQTemplateContext(
            project: project.name,
            ticket: ticket,
            initialColor: initialColor,
            finalColor: finalColor,
            rumorColor: rumorColor,
            ownerName: ownerName,
            topicEn: topicsEN[topicAIndex],
            topicZh: topicsZH[topicAIndex],
            topic2En: topicsEN[topicBIndex],
            topic2Zh: topicsZH[topicBIndex],
            weekNumber: 1 + rng.int(8),
            metricA: 40 + rng.int(25),
            yieldPercent: 88 + rng.int(10),
            delta: 3 + rng.int(15),
            oldForecast: oldForecast,
            currentForecast: currentForecast
        )

        let locale = targetEnglish * 2 > BUQContract.linesPerMeeting ? "en-US" : "zh-CN"
        var lines: [String] = []
        lines.reserveCapacity(BUQContract.linesPerMeeting)
        for slot in 0..<BUQContract.linesPerMeeting {
            let english = englishFlags[slot]
            let seconds = BUQContract.slotBases[slot] + jitter(for: slot, rng: &rng)
            lines.append("[\(stamp(seconds))s] \(templateText(slot: slot, english: english, context: context))")
        }

        let lastBase = BUQContract.slotBases[BUQContract.slotClosing]
        let lastUpper = lastBase + 45
        let passSeconds = lastUpper + 20 + Double(rng.int(25))
        let pass = MeetingTranscriptPass(
            locale: locale,
            seconds: passSeconds,
            text: lines.joined(separator: "\n")
        )

        // Day 0 is the sentinel alone. Remaining meetings share days in groups
        // of six, at realistic office hours, all in UTC so day keys are stable.
        let dayOffset = 1 + (index - 1) / BUQContract.meetingsPerDay
        let slotInDay = (index - 1) % BUQContract.meetingsPerDay
        let hours = [9, 10, 11, 14, 15, 16]
        let minute = rng.int(12) * 5
        let createdAt = baseDate.addingTimeInterval(
            Double(dayOffset) * 86_400 + Double(hours[slotInDay]) * 3_600 + Double(minute) * 60
        )

        let meetingID = UUID(uuidString: uuidString(prefix: "A11CE000-0000-4000-8000-", index: index))!
        let meeting = MeetingRecord(
            id: meetingID,
            title: "\(project.name) \(scenario)",
            createdAt: createdAt,
            passes: [pass]
        )

        let noteID = UUID(uuidString: uuidString(prefix: "B0B00000-0000-4000-8000-", index: index))!
        let noteIsEnglish = (rng.next() & 1) == 0
        let noteTitle = noteIsEnglish ? "Recap: packaging plan and next steps" : "会议纪要：包装安排"
        let noteBody: String
        if noteIsEnglish {
            noteBody = "Summary: the pilot starts with \(initialColor) packaging. "
                + "Decision: use \(finalColor) for the rollout. "
                + "Action: \(ownerName) shares the checklist by the deadline."
        } else {
            noteBody = "摘要：试产先用 \(initialColor) 包装。"
                + "决定：发布改用 \(finalColor) 包装。"
                + "行动：\(ownerName) 在截止日前发出 checklist。"
        }
        let modifiedAt = createdAt.addingTimeInterval(3_600 + Double(300 + rng.int(3_300)))
        let note = NoteRecord(
            id: noteID,
            title: noteTitle,
            body: noteBody,
            modifiedAt: modifiedAt,
            links: [MemoryLink(kind: .meeting, id: meetingID)]
        )

        let proposalKeyword = englishFlags[BUQContract.slotProposal] ? "proposal" : "提议"
        return BUQCase(
            index: index,
            meeting: meeting,
            note: note,
            ticket: ticket,
            profile: profile,
            locale: locale,
            proposalKeyword: proposalKeyword,
            initialColor: initialColor,
            finalColor: finalColor,
            rumorColor: rumorColor,
            ownerName: ownerName,
            actionIsEnglish: actionIsEnglish,
            proposalSegmentID: "\(locale):\(BUQContract.slotProposal)",
            correctionSegmentID: "\(locale):\(BUQContract.slotCorrection)",
            initialDecisionSegmentID: "\(locale):\(BUQContract.slotInitialDecision)",
            ownerSegmentID: "\(locale):\(BUQContract.slotOwner)",
            rumorSegmentID: "\(locale):\(BUQContract.slotRumor)",
            proposalQuery: "\(ticket) \(proposalKeyword)",
            correctionQuery: "\(ticket) \(finalColor)",
            rumorQuery: "\(ticket) \(rumorColor)",
            ownerQuery: "\(ticket) checklist",
            mixedNoteQuery: "\(initialColor) \(finalColor)",
            missingQuery: "ghost\(padded(index, width: 3)) phantom"
        )
    }

    static func templateText(slot: Int, english: Bool, context c: BUQTemplateContext) -> String {
        switch slot {
        case 0:
            return english
                ? "Opening the \(c.project) sync for \(c.ticket); thanks everyone for joining on time."
                : "现在开始 \(c.project) 的这次同步会，围绕 \(c.ticket) 展开，谢谢大家准时参加。"
        case 1:
            return english
                ? "Agenda for today: packaging status, cost numbers, and the owner update for \(c.ticket)."
                : "今天的议程有三项：包装进度、成本数字，以及 \(c.ticket) 的负责人更新。"
        case 2:
            return english
                ? "The \(c.project) status is steady; the line trial finished at \(c.yieldPercent) percent yield this morning."
                : "\(c.project) 这边进度平稳，今天上午的试产良率是 \(c.yieldPercent)%。"
        case 3:
            return english
                ? "The current batch ran \(c.metricA) units per hour, which is close to the weekly target."
                : "当前批次每小时产出 \(c.metricA) 台，已经接近本周目标。"
        case 4:
            return english
                ? "Rumor check for \(c.ticket): we will not use \(c.rumorColor) packaging; that color was only last quarter's sample."
                : "关于 \(c.ticket) 的辟谣：这次不会用 \(c.rumorColor) 包装，那个颜色只是上个季度的样品。"
        case 5:
            return english
                ? "Last time the team flagged the \(c.topicEn) risk, and the mitigation is still on track."
                : "上次团队提到 \(c.topicZh) 的风险，目前的缓解措施还在按计划推进。"
        case 6:
            return english
                ? "Design shared an updated artwork proof, and the printer returned comments this afternoon."
                : "设计发来了更新后的打样稿，印厂今天下午也给了反馈。"
        case 7:
            return english
                ? "The open question is whether the second line can absorb the extra volume in week \(c.weekNumber)."
                : "目前的疑问是，第二条生产线在第 \(c.weekNumber) 周能否消化新增的量。"
        case 8:
            return english
                ? "Operations prefers a smaller first batch so the warehouse has time to adjust the layout."
                : "运营更倾向先做小批量，这样仓库有时间调整库位。"
        case 9:
            return english
                ? "The cost sheet shows a difference of \(c.delta) cents per unit between the two suppliers."
                : "成本表上，两家供应商每件的报价差是 \(c.delta) 分。"
        case 10:
            return english
                ? "Proposal: test the \(c.ticket) route with the \(c.initialColor) packaging before the full rollout."
                : "中间提议：先用 \(c.initialColor) 包装测试 \(c.ticket) 这条路线，目前只是提议，先不做结论。"
        case 11:
            return english
                ? "Sales thinks the new look fits the holiday shelf better than the plain box."
                : "销售觉得新版外观比普通纸盒更适合节日货架。"
        case 12:
            return english
                ? "Storage space is tight, so the team can hold only forty boxes until next month."
                : "仓库空间比较紧，下个月之前最多只能放四十箱。"
        case 13:
            return english
                ? "The old forecast mentioned \(c.oldForecast) units, but the current plan is \(c.currentForecast) units for this phase."
                : "之前提过的 \(c.oldForecast) 台是旧预测，现在这一阶段按 \(c.currentForecast) 台来准备。"
        case 14:
            if english {
                return "\(c.ownerName) needs to publish the \(c.ticket) checklist by December 18, 2026."
            }
            return "\(c.ownerName)，请你负责在周五之前发出 \(c.ticket) checklist。"
        case 15:
            return english
                ? "Quality ran the drop test twice and logged no cracks in either run."
                : "质量那边做了两次跌落测试，两次都没有出现开裂。"
        case 16:
            return english
                ? "Customer support asked for a short note about the \(c.topic2En) change before the weekend."
                : "客服希望在周末之前拿到一份关于 \(c.topic2Zh) 变更的简短说明。"
        case 17:
            return english
                ? "Finance will share the updated margin sheet with the leads after the pilot review."
                : "财务会在试产评审之后把更新后的毛利表发给各位负责人。"
        case 18:
            return english
                ? "We reviewed both packaging options and the cost sheet, and the team is ready to settle it at the end."
                : "两种包装方案和成本表都过了一遍，团队准备在会议最后再拍板。"
        case 19:
            return english
                ? "We decided to use the \(c.initialColor) packaging for the \(c.ticket) rollout."
                : "我们决定 \(c.ticket) 的发布先用 \(c.initialColor) 包装。"
        case 20:
            return english
                ? "Finance confirmed the numbers on the slide and the freight estimate is unchanged."
                : "财务确认了幻灯片上的数字，运费估算没有变化。"
        case 21:
            return english
                ? "Correction: we decided to use the \(c.finalColor) packaging for the \(c.ticket) rollout instead of \(c.initialColor)."
                : "更正一下，我们决定 \(c.ticket) 的发布改用 \(c.finalColor) 包装，不用 \(c.initialColor)。"
        case 22:
            return english
                ? "Thanks everyone, see you at the next \(c.project) sync."
                : "谢谢大家，下次 \(c.project) 同步会再见。"
        default:
            return ""
        }
    }
}

// MARK: - Shared small helpers

enum BUQChecks {
    static func sampleIndices(count: Int, maxSamples: Int) -> [Int] {
        guard count > 0 else { return [] }
        let sampleCount = min(count, maxSamples)
        if sampleCount == count { return Array(0..<count) }
        var result: [Int] = []
        for step in 0..<sampleCount {
            let raw = Double(step) * Double(count - 1) / Double(sampleCount - 1)
            let index = Int(raw.rounded())
            if result.last != index { result.append(index) }
        }
        if result.last != count - 1 { result.append(count - 1) }
        return result
    }

    static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                return true
            default:
                return false
            }
        }
    }

    static func containsASCIILetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
        }
    }

    static func validCitation(_ number: Int, count: Int) -> Bool {
        count > 0 && number >= 1 && number <= count
    }

    static func replacingSegment(
        in meeting: MeetingRecord,
        segmentID: String,
        with newText: String
    ) -> MeetingRecord? {
        guard meeting.passes.count == 1,
              let colon = segmentID.lastIndex(of: ":"),
              let lineIndex = Int(segmentID[segmentID.index(after: colon)...]) else { return nil }
        let locale = String(segmentID[..<colon])
        guard meeting.passes[0].locale == locale else { return nil }
        var lines = meeting.passes[0].text.components(separatedBy: "\n")
        guard lines.indices.contains(lineIndex) else { return nil }
        let original = lines[lineIndex]
        let prefix: String
        if original.hasPrefix("["), let close = original.firstIndex(of: "]") {
            prefix = String(original[...close]) + " "
        } else {
            prefix = ""
        }
        lines[lineIndex] = prefix + newText
        var copy = meeting
        copy.passes = [
            MeetingTranscriptPass(
                locale: meeting.passes[0].locale,
                seconds: meeting.passes[0].seconds,
                text: lines.joined(separator: "\n")
            )
        ]
        copy.recordCorrection(TranscriptCorrection(
            segmentID: segmentID,
            previousText: meeting.segments.first(where: { $0.id == segmentID })?.text ?? "",
            correctedText: newText,
            at: meeting.createdAt.addingTimeInterval(4_000)
        ))
        return copy
    }

    static func isPrefix(_ small: BUQFixture, of large: BUQFixture) -> Bool {
        guard small.count <= large.count else { return false }
        for index in 0..<small.count {
            let a = small.cases[index]
            let b = large.cases[index]
            if a.meeting.id != b.meeting.id
                || a.meeting.title != b.meeting.title
                || a.meeting.createdAt != b.meeting.createdAt
                || a.meeting.passes != b.meeting.passes { return false }
            if a.note != b.note { return false }
            if a.ticket != b.ticket
                || a.proposalKeyword != b.proposalKeyword
                || a.initialColor != b.initialColor
                || a.finalColor != b.finalColor
                || a.rumorColor != b.rumorColor
                || a.ownerName != b.ownerName
                || a.proposalQuery != b.proposalQuery
                || a.correctionQuery != b.correctionQuery
                || a.rumorQuery != b.rumorQuery
                || a.ownerQuery != b.ownerQuery
                || a.mixedNoteQuery != b.mixedNoteQuery
                || a.missingQuery != b.missingQuery { return false }
        }
        return true
    }
}

final class BUQRecorder {
    private(set) var total = 0
    private(set) var failures: [String] = []

    func expect(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
        total += 1
        if !condition() { failures.append(message()) }
    }
}

struct BUQScaleResult {
    let checks: Int
    let failures: [String]
    let metrics: [String]
}

struct BUQError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Main harness

@main
struct CheckBuildUsefulness {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            var counts: [Int] = []
            var writePath: String?
            var index = 0

            func nextValue(for flag: String) throws -> String {
                guard index + 1 < arguments.count else {
                    throw BUQError("\(flag) requires a value")
                }
                index += 2
                return arguments[index - 1]
            }

            while index < arguments.count {
                let argument = arguments[index]
                switch argument {
                case "--count":
                    let raw = try nextValue(for: "--count")
                    guard let value = Int(raw), BUQContract.allowedCounts.contains(value) else {
                        throw BUQError("--count must be one of 10, 100, 500 (got \(raw))")
                    }
                    counts.append(value)
                case "--write-fixture":
                    writePath = try nextValue(for: "--write-fixture")
                case "--help", "-h":
                    printUsage()
                    return
                default:
                    throw BUQError("unknown argument: \(argument)")
                }
            }

            var seen = Set<Int>()
            counts = counts.filter { seen.insert($0).inserted }

            if let path = writePath {
                guard counts.count == 1 else {
                    throw BUQError("--write-fixture requires exactly one --count 10|100|500")
                }
                guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BUQError("--write-fixture requires a non-empty path")
                }
                try writeFixture(to: path, count: counts[0])
                return
            }

            if counts.isEmpty { counts = BUQContract.allowedCounts }
            let succeeded = runScales(counts)
            if !succeeded { exit(1) }
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            printUsage()
            exit(2)
        }
    }

    static func printUsage() {
        print("""
        Usage:
          check-build-usefulness [--count 10|100|500 ...]
          check-build-usefulness --write-fixture PATH --count 10|100|500

        With no arguments, runs the deterministic QC harness at 10, 100 and 500 meetings.
        --write-fixture emits the legacy store JSON {"meetings":[...],"notes":[...]}
        using the same fixture generator after verifying the written round-trip.
        Fixed contract:
          transcript query "\(BUQContract.transcriptQuery)" -> meeting title "\(BUQContract.expectedMeetingTitle)"
          note-only query  "\(BUQContract.noteQuery)" -> note title "\(BUQContract.expectedNoteTitle)"
          missing query    "\(BUQContract.missingQuery)" -> no hits
        """)
    }

    // MARK: Fixture writing

    static func writeFixture(to path: String, count: Int) throws {
        let fixture = BUQGenerator.make(count: count)
        let store = BUQStoreFixture(meetings: fixture.meetings, notes: fixture.notes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)

        let expanded = (path as NSString).expandingTildeInPath
        let url: URL
        if (expanded as NSString).isAbsolutePath {
            url = URL(fileURLWithPath: expanded)
        } else {
            url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(expanded)
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)

        let decoded = try JSONDecoder().decode(BUQStoreFixture.self, from: Data(contentsOf: url))
        guard decoded.meetings.count == count, decoded.notes.count == count else {
            throw BUQError("written fixture failed round-trip count check")
        }
        for index in 0..<count {
            let expected = fixture.cases[index]
            let meeting = decoded.meetings[index]
            let note = decoded.notes[index]
            guard meeting.id == expected.meeting.id,
                  meeting.title == expected.meeting.title,
                  meeting.createdAt == expected.meeting.createdAt,
                  meeting.passes == expected.meeting.passes,
                  note == expected.note else {
                throw BUQError("written fixture failed round-trip content check at index \(index)")
            }
        }
        if let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            guard Set(root.keys) == Set(["meetings", "notes"]) else {
                throw BUQError("written fixture root keys are not exactly meetings and notes")
            }
        } else {
            throw BUQError("written fixture root is not a JSON object")
        }

        let snapshot = SearchSnapshot(meetings: decoded.meetings, notes: decoded.notes)
        let meetingHits = snapshot.outcome(query: BUQContract.transcriptQuery, filters: .none).hits
        guard !meetingHits.isEmpty,
              meetingHits.first?.title == BUQContract.expectedMeetingTitle,
              meetingHits.allSatisfy({
                  $0.title == BUQContract.expectedMeetingTitle
                      && $0.source.kind == .meeting
                      && $0.segmentID != nil
              }) else {
            throw BUQError("written fixture failed the transcript contract query")
        }
        let noteHits = snapshot.outcome(query: BUQContract.noteQuery, filters: .none).hits
        var noteContractOK = false
        if noteHits.count == 1, let hit = noteHits.first, case .note = hit.source.kind,
           hit.title == BUQContract.expectedNoteTitle,
           hit.segmentID == nil, hit.locale == nil, hit.timestamp != nil {
            noteContractOK = true
        }
        guard noteContractOK else {
            throw BUQError("written fixture failed the note-only contract query")
        }

        print("Wrote legacy store fixture: \(url.path)")
        print("  \(count) meetings, \(count) linked notes, \(data.count) bytes, synthetic data only")
        print("  JSON: {\"meetings\":[...],\"notes\":[...]} (Foundation default Date encoding)")
        print("  transcript query \"\(BUQContract.transcriptQuery)\" -> \"\(BUQContract.expectedMeetingTitle)\" (\(meetingHits.count) transcript hits, all same title)")
        print("  note-only query \"\(BUQContract.noteQuery)\" -> \"\(BUQContract.expectedNoteTitle)\" (1 note hit, segmentID nil, linked transcript has no marker)")
    }

    // MARK: Run all requested scales

    static func runScales(_ counts: [Int]) -> Bool {
        var fixtures: [Int: BUQFixture] = [:]
        for count in counts {
            fixtures[count] = BUQGenerator.make(count: count)
        }

        var totalChecks = 0
        var totalFailures = 0
        var ok = true

        for count in counts {
            guard let fixture = fixtures[count] else { continue }
            do {
                let result = try runScale(count: count, fixture: fixture)
                print("=== Scale \(count) meetings ===")
                for line in result.metrics { print("  " + line) }
                let passed = result.checks - result.failures.count
                print("  Checks: \(passed)/\(result.checks) passed")
                if result.failures.isEmpty {
                    print("  Result: PASS")
                } else {
                    print("  Result: FAIL (\(result.failures.count) failed)")
                    for failure in result.failures.prefix(40) {
                        print("  FAIL - " + failure)
                    }
                    if result.failures.count > 40 {
                        print("  ... and \(result.failures.count - 40) more failures")
                    }
                    ok = false
                }
                totalChecks += result.checks
                totalFailures += result.failures.count
            } catch {
                print("=== Scale \(count) meetings ===")
                print("  Result: FAIL (harness error: \(error.localizedDescription))")
                ok = false
                totalFailures += 1
                totalChecks += 1
            }
            print("")
        }

        // Prefix/determinism across scales: meeting i is identical at every count.
        let sortedCounts = counts.sorted()
        if sortedCounts.count > 1 {
            var prefixOK = true
            for smallCount in sortedCounts {
                for largeCount in sortedCounts where largeCount > smallCount {
                    guard let small = fixtures[smallCount], let large = fixtures[largeCount] else { continue }
                    if !BUQChecks.isPrefix(small, of: large) {
                        prefixOK = false
                        print("FAIL - fixtures at \(largeCount) are not prefix-consistent with \(smallCount)")
                    }
                }
            }
            totalChecks += 1
            if !prefixOK { totalFailures += 1 }
            print("Cross-scale prefix stability (10 subset of 100 subset of 500): \(prefixOK ? "PASS" : "FAIL")")
        }

        // Re-generating the same count must produce byte-identical legacy JSON.
        var repeatOK = true
        for count in counts {
            guard let first = fixtures[count] else { continue }
            let second = BUQGenerator.make(count: count)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let a = try? encoder.encode(BUQStoreFixture(meetings: first.meetings, notes: first.notes))
            let b = try? encoder.encode(BUQStoreFixture(meetings: second.meetings, notes: second.notes))
            if a == nil || b == nil || a != b {
                repeatOK = false
                print("FAIL - fixture generation for count \(count) is not repeatable byte-for-byte")
            }
        }
        totalChecks += 1
        if !repeatOK { totalFailures += 1 }
        print("Repeatable generation (same count -> identical sorted-key JSON): \(repeatOK ? "PASS" : "FAIL")")

        print("")
        print("Fixed contract (identical at counts 10, 100, and 500):")
        print("  Transcript route: query \"\(BUQContract.transcriptQuery)\" -> unique expected meeting title \"\(BUQContract.expectedMeetingTitle)\"")
        print("  Notes route:      query \"\(BUQContract.noteQuery)\" -> unique expected note title \"\(BUQContract.expectedNoteTitle)\"")
        print("  Missing evidence: query \"\(BUQContract.missingQuery)\" -> zero hits, deterministic abstention prompt/parser path")
        print("  Legacy fixture:   {\"meetings\":[...],\"notes\":[...]} via --write-fixture PATH --count 10|100|500")
        print("")
        print("Deterministic coverage exercised:")
        print("  Fixture timestamps spanning an hour, seeded EN/zh mix and distractors, middle proposal,")
        print("  late initial decision + corrected decision, explicit grounded owner/deadline, linked notes.")
        print("  SearchSnapshot/MemorySearch retrieval, evidence/citation round-trip, edit/delete staleness,")
        print("  DayRecapPlanner reuse/rebuild/removal counts, ExtractiveSummarizer, CommitmentSpotter,")
        print("  and notes/transcript separation.")
        print("NOT exercised (not claimed):")
        print("  - LLM usefulness/faithfulness/tone/latency: no FoundationModels, Qwen, or other LLM is called.")
        print("  - No real recordings, real data, audio/ASR, UI rendering, persistence store, or simulator/app run.")
        print("  - Per-meeting retrieval/citation/staleness/spotter/extractive checks are sampled:")
        print("    count 10 = all 10 meetings; counts 100 and 500 = 12 deterministic sampled meetings each.")
        print("    All meetings are structurally checked, JSON round-tripped, linked, and included in recaps.")
        print("")
        print("Overall deterministic checks: \(totalChecks - totalFailures)/\(totalChecks) passed\(totalFailures == 0 ? "" : " (\(totalFailures) failed)")")
        return ok && totalFailures == 0
    }

    // MARK: One scale

    static func runScale(count: Int, fixture: BUQFixture) throws -> BUQScaleResult {
        let rec = BUQRecorder()
        let meetings = fixture.meetings
        let notes = fixture.notes
        let cases = fixture.cases
        let sentinel = cases[0]
        let calendar = BUQGenerator.calendar
        let embedder = LexicalEmbedder(dimension: 512)

        // MARK: Fixture-level invariants

        rec.expect(meetings.count == count, "fixture should contain \(count) meetings, got \(meetings.count)")
        rec.expect(notes.count == count, "fixture should contain \(count) notes, got \(notes.count)")
        rec.expect(Set(meetings.map(\.id)).count == count, "meeting IDs should be unique")
        rec.expect(Set(notes.map(\.id)).count == count, "note IDs should be unique")
        rec.expect(Set(cases.map(\.ticket)).count == count, "fictional work-item codes should be unique")
        rec.expect(Set(meetings.map(\.id)).isDisjoint(with: Set(notes.map(\.id))), "meeting and note IDs should not collide")

        rec.expect(sentinel.meeting.title == BUQContract.expectedMeetingTitle,
                   "index 0 meeting title should be \(BUQContract.expectedMeetingTitle)")
        rec.expect(sentinel.note.title == BUQContract.expectedNoteTitle,
                   "index 0 note title should be \(BUQContract.expectedNoteTitle)")
        rec.expect(sentinel.note.links.contains(MemoryLink(kind: .meeting, id: sentinel.meeting.id)),
                   "the note-only sentinel note should link to the sentinel meeting")
        let sentinelPhraseLines = sentinel.meeting.segments.filter {
            $0.text.lowercased().contains(BUQContract.transcriptQuery)
        }.count
        rec.expect(sentinelPhraseLines == BUQContract.sentinelPhraseLineCount,
                   "sentinel transcript should contain \"\(BUQContract.transcriptQuery)\" in exactly \(BUQContract.sentinelPhraseLineCount) lines")
        let sentinelNoteBlob = (sentinel.note.title + " " + sentinel.note.body).lowercased()
        rec.expect(sentinelNoteBlob.contains(BUQContract.noteQuery),
                   "sentinel note title/body should carry the note-only marker \"\(BUQContract.noteQuery)\"")
        let sentinelTranscriptBlob = (sentinel.meeting.title + " " + sentinel.meeting.passes.map(\.text).joined(separator: " ")).lowercased()
        rec.expect(!sentinelTranscriptBlob.contains("saffron") && !sentinelTranscriptBlob.contains("follow-up"),
                   "sentinel transcript must not contain the note-only marker words")
        rec.expect(!sentinelNoteBlob.contains("marigold") && !sentinelNoteBlob.contains("launch"),
                   "sentinel note must not contain the meeting-route words marigold/launch")
        rec.expect(!sentinelNoteBlob.contains(sentinel.ticket.lowercased()),
                   "sentinel note must not embed the transcript work-item code as an answer key")

        var sentinelMissingClean = true
        for word in ["obsidian", "telemetry", "ghost", "phantom"] {
            if sentinelTranscriptBlob.contains(word) || sentinelNoteBlob.contains(word) {
                sentinelMissingClean = false
            }
        }
        rec.expect(sentinelMissingClean, "sentinel transcript/note must not contain missing-query words")

        var randomReservedViolations: [String] = []
        for c in cases.dropFirst() {
            let blob = (
                c.meeting.title + " "
                    + c.meeting.passes.map(\.text).joined(separator: " ") + " "
                    + c.note.title + " " + c.note.body
            ).lowercased()
            for word in BUQContract.reservedWords where blob.contains(word) {
                randomReservedViolations.append("meeting \(c.index) contains reserved word \"\(word)\"")
            }
        }
        rec.expect(randomReservedViolations.isEmpty,
                   "random meetings/notes must not use reserved contract words: \(randomReservedViolations.prefix(3).joined(separator: "; "))")

        // Legacy-store JSON shape and round-trip.
        let store = BUQStoreFixture(meetings: meetings, notes: notes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let storeData = try encoder.encode(store)
        let decodedStore = try JSONDecoder().decode(BUQStoreFixture.self, from: storeData)
        rec.expect(decodedStore.meetings.count == count && decodedStore.notes.count == count,
                   "legacy store JSON should round-trip all meetings and notes")
        rec.expect(decodedStore.notes == notes, "notes (including links and modifiedAt) should round-trip exactly")
        if let root = try JSONSerialization.jsonObject(with: storeData) as? [String: Any] {
            rec.expect(Set(root.keys) == Set(["meetings", "notes"]),
                       "legacy store JSON root keys should be exactly meetings and notes")
        } else {
            rec.expect(false, "legacy store JSON root should be an object")
        }
        var meetingRoundTripOK = true
        for index in 0..<count {
            let original = cases[index].meeting
            let restored = decodedStore.meetings[index]
            if original.id != restored.id
                || original.title != restored.title
                || original.createdAt != restored.createdAt
                || original.passes != restored.passes
                || original.segments != restored.segments {
                meetingRoundTripOK = false
                break
            }
        }
        rec.expect(meetingRoundTripOK, "every meeting (passes, dates, derived segments) should round-trip through legacy store JSON")

        // MARK: Per-meeting structural realism (every meeting)

        var totalSegments = 0
        for c in cases {
            let meeting = c.meeting
            let note = c.note
            let segments = meeting.segments
            totalSegments += segments.count
            rec.expect(segments.count == BUQContract.linesPerMeeting,
                       "meeting \(c.index) should parse into \(BUQContract.linesPerMeeting) transcript segments (got \(segments.count))")
            guard segments.count == BUQContract.linesPerMeeting else { continue }

            let expectedIDs = (0..<BUQContract.linesPerMeeting).map { "\(c.locale):\($0)" }
            rec.expect(segments.map(\.id) == expectedIDs,
                       "meeting \(c.index) should have stable locale:lineIndex citation ids")
            rec.expect(meeting.passes.count == 1 && meeting.passes[0].locale == c.locale,
                       "meeting \(c.index) should have one pass in locale \(c.locale)")
            rec.expect(segments.allSatisfy { $0.locale == c.locale && $0.timestamp != nil && $0.timing != nil },
                       "meeting \(c.index) lines should all carry parseable timestamps")
            rec.expect(segments.allSatisfy { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty },
                       "meeting \(c.index) lines should not be empty")

            let starts = segments.compactMap { $0.timing?.start }
            rec.expect(starts.count == BUQContract.linesPerMeeting,
                       "meeting \(c.index) should expose \(BUQContract.linesPerMeeting) parsed starts")
            if starts.count == BUQContract.linesPerMeeting {
                let increasing = zip(starts, starts.dropFirst()).allSatisfy { pair in pair.0 < pair.1 }
                rec.expect(increasing, "meeting \(c.index) timestamps should be strictly increasing")
                rec.expect(starts[0] >= 0 && starts[0] <= 4,
                           "meeting \(c.index) should open near 0s (got \(starts[0]))")
                rec.expect(starts[BUQContract.slotClosing] >= 3530 && starts[BUQContract.slotClosing] <= 3590,
                           "meeting \(c.index) should end near the hour (got \(starts[BUQContract.slotClosing])s)")
                rec.expect(starts[BUQContract.slotClosing] - starts[0] >= 3500 && starts[BUQContract.slotClosing] < 3600,
                           "meeting \(c.index) should span roughly an hour within 3600s")
                rec.expect(meeting.passes[0].seconds >= starts[BUQContract.slotClosing]
                            && meeting.passes[0].seconds <= 3660,
                           "meeting \(c.index) pass length should cover the last line and stay near an hour")
                rec.expect(starts[BUQContract.slotProposal] >= 1500 && starts[BUQContract.slotProposal] <= 1780,
                           "meeting \(c.index) proposal should be in the middle third (got \(starts[BUQContract.slotProposal])s)")
                rec.expect(starts[BUQContract.slotRumor] >= 580 && starts[BUQContract.slotRumor] <= 660,
                           "meeting \(c.index) rumor distractor should be early (got \(starts[BUQContract.slotRumor])s)")
                rec.expect(starts[BUQContract.slotOwner] >= 2240 && starts[BUQContract.slotOwner] <= 2360,
                           "meeting \(c.index) owner/deadline line should sit in the second half (got \(starts[BUQContract.slotOwner])s)")
                rec.expect(starts[BUQContract.slotInitialDecision] >= 2990 && starts[BUQContract.slotInitialDecision] <= 3110,
                           "meeting \(c.index) initial decision should be late (got \(starts[BUQContract.slotInitialDecision])s)")
                rec.expect(starts[BUQContract.slotCorrection] >= 3330 && starts[BUQContract.slotCorrection] <= 3440,
                           "meeting \(c.index) corrected decision should be later still (got \(starts[BUQContract.slotCorrection])s)")
                rec.expect(starts[BUQContract.slotCorrection] - starts[BUQContract.slotInitialDecision] >= 200,
                           "meeting \(c.index) correction should clearly follow the initial decision")
                rec.expect(starts[BUQContract.slotProposal] < starts[BUQContract.slotInitialDecision]
                            && starts[BUQContract.slotInitialDecision] < starts[BUQContract.slotCorrection]
                            && starts[BUQContract.slotCorrection] < starts[BUQContract.slotClosing],
                           "meeting \(c.index) should order proposal, initial decision, correction, closing")
            }

            let texts = segments.map(\.text)
            let lower = texts.map { $0.lowercased() }
            let ticketLower = c.ticket.lowercased()
            let initialLower = c.initialColor.lowercased()
            let finalLower = c.finalColor.lowercased()
            let rumorLower = c.rumorColor.lowercased()

            rec.expect(c.initialColor != c.finalColor && c.initialColor != c.rumorColor && c.finalColor != c.rumorColor,
                       "meeting \(c.index) should use three distinct seeded colors")
            rec.expect(lower[BUQContract.slotProposal].contains(ticketLower)
                        && lower[BUQContract.slotProposal].contains(initialLower)
                        && lower[BUQContract.slotProposal].contains(c.proposalKeyword.lowercased()),
                       "meeting \(c.index) proposal should carry its code, initial color and proposal keyword")
            rec.expect(lower[BUQContract.slotInitialDecision].contains(ticketLower)
                        && lower[BUQContract.slotInitialDecision].contains(initialLower)
                        && (lower[BUQContract.slotInitialDecision].contains("decided")
                            || lower[BUQContract.slotInitialDecision].contains("决定")),
                       "meeting \(c.index) initial late decision should state the initial color explicitly")
            rec.expect(lower[BUQContract.slotCorrection].contains(ticketLower)
                        && lower[BUQContract.slotCorrection].contains(finalLower)
                        && lower[BUQContract.slotCorrection].contains(initialLower)
                        && (lower[BUQContract.slotCorrection].contains("correction")
                            || lower[BUQContract.slotCorrection].contains("更正"))
                        && (lower[BUQContract.slotCorrection].contains("decided")
                            || lower[BUQContract.slotCorrection].contains("决定")),
                       "meeting \(c.index) late correction should explicitly replace the initial color")
            let ownerText = texts[BUQContract.slotOwner]
            let ownerLower = ownerText.lowercased()
            rec.expect(ownerLower.contains(ticketLower)
                        && ownerLower.contains("checklist")
                        && ownerText.contains(c.ownerName)
                        && (ownerText.contains("December 18, 2026") || ownerText.contains("周五")),
                       "meeting \(c.index) owner line should name the owner, code, checklist and deadline")
            rec.expect(ownerLower.contains("needs to") || ownerText.contains("请你负责"),
                       "meeting \(c.index) owner line should use a recognizable commitment form")
            rec.expect(lower[BUQContract.slotRumor].contains(ticketLower)
                        && lower[BUQContract.slotRumor].contains(rumorLower),
                       "meeting \(c.index) rumor distractor should carry its code and rejected color")

            let hanLines = texts.filter(BUQChecks.containsHan).count
            let expectedHanLines: Int
            switch c.profile {
            case .englishDominant: expectedHanLines = 7
            case .chineseDominant: expectedHanLines = 16
            case .codeSwitched: expectedHanLines = 11
            }
            rec.expect(hanLines == (c.index == 0 ? 0 : expectedHanLines),
                       "meeting \(c.index) should have the seeded EN/zh line mix (\(c.index == 0 ? 0 : expectedHanLines) Han lines, got \(hanLines))")
            if c.index > 0 {
                rec.expect(BUQChecks.containsASCIILetter(meeting.passes[0].text),
                           "random meeting \(c.index) should mix Latin-script text with Han lines")
            }

            rec.expect(note.links.contains(MemoryLink(kind: .meeting, id: meeting.id)),
                       "note \(c.index) should link to its meeting")
            rec.expect(note.links.allSatisfy { $0.kind == .meeting && $0.id == meeting.id },
                       "note \(c.index) should keep its link as a meeting link")
            rec.expect(note.modifiedAt > meeting.createdAt.addingTimeInterval(3_600),
                       "note \(c.index) should be edited after the one-hour meeting")
            rec.expect(note.title.count <= 80 && note.body.count <= 260,
                       "note \(c.index) should stay short and realistic")
            rec.expect(!note.title.contains(c.ticket) && !note.body.contains(c.ticket),
                       "note \(c.index) should not embed the transcript work-item code")
            rec.expect(note.body.lowercased().contains(initialLower)
                        && note.body.lowercased().contains(finalLower),
                       "note \(c.index) should summarize both packaging colors")
        }

        // MARK: Fixed contract queries (every scale)

        let snapshot = SearchSnapshot(meetings: meetings, notes: notes)
        let fixedOutcome = snapshot.outcome(query: BUQContract.transcriptQuery, filters: .none)
        let fixedHits = fixedOutcome.hits
        rec.expect(fixedHits.count == BUQContract.sentinelPhraseLineCount,
                   "transcript query \"\(BUQContract.transcriptQuery)\" should match exactly \(BUQContract.sentinelPhraseLineCount) transcript lines (got \(fixedHits.count))")
        rec.expect(!fixedHits.isEmpty, "transcript contract query should return hits")
        rec.expect(fixedHits.allSatisfy {
            $0.title == BUQContract.expectedMeetingTitle
                && $0.source.kind == .meeting
                && $0.source.id == sentinel.meeting.id
                && $0.segmentID != nil
                && $0.locale == sentinel.locale
        }, "every hit for \"\(BUQContract.transcriptQuery)\" should belong to the unique \"\(BUQContract.expectedMeetingTitle)\" meeting as transcript evidence")
        rec.expect(fixedHits.first?.title == BUQContract.expectedMeetingTitle,
                   "top hit for \"\(BUQContract.transcriptQuery)\" should have title \"\(BUQContract.expectedMeetingTitle)\"")
        rec.expect(fixedHits.first?.text.lowercased().contains(BUQContract.transcriptQuery) == true,
                   "top excerpt for the fixed meeting query should contain the phrase")
        rec.expect(fixedOutcome.browseHits.isEmpty,
                   "unfiltered fixed meeting query should not emit browse-fallback rows")

        let directFixed = MemorySearch.hits(query: BUQContract.transcriptQuery, meetings: meetings, notes: notes)
        rec.expect(directFixed == fixedHits,
                   "SearchSnapshot outcome should equal direct MemorySearch.hits for the fixed meeting query")

        let fixedEvidence = MemorySearch.evidence(from: fixedHits, meetings: meetings)
        rec.expect(fixedEvidence.count == fixedHits.count && fixedEvidence.count <= MemorySearch.evidenceLimit,
                   "fixed meeting evidence should be bounded and come from the transcript hits")
        rec.expect(fixedEvidence.enumerated().allSatisfy { $0.element.number == $0.offset + 1 },
                   "Ask evidence should be numbered 1...n")
        rec.expect(fixedEvidence.allSatisfy { item in
            guard let segmentID = item.hit.segmentID,
                  let segment = sentinel.meeting.segments.first(where: { $0.id == segmentID }) else { return false }
            return segment.text == item.sourceText && item.hit.source.id == sentinel.meeting.id
        }, "fixed meeting evidence should keep verbatim segment source text")
        rec.expect(!fixedEvidence.isEmpty && MemorySearch.validate(fixedEvidence, meetings: meetings).allSatisfy { $0 },
                   "unchanged fixed meeting evidence should validate as current")

        let fixedQuestion = "What did the review decide about the Marigold launch packaging?"
        let fixedPrompt = MemorySearch.askPrompt(question: fixedQuestion, evidence: fixedEvidence)
        rec.expect(fixedPrompt.contains("Question: \(fixedQuestion)")
                    && fixedPrompt.contains("[1]")
                    && fixedPrompt.contains("CITATIONS:")
                    && fixedPrompt.contains("Insufficient evidence"),
                   "fixed Ask prompt should include the question, numbered evidence and citation rules")
        rec.expect(!fixedPrompt.contains("Saffron follow-up") && !fixedPrompt.lowercased().contains("dry-run plan"),
                   "fixed meeting Ask prompt must not leak the linked note or note-only text")
        let fixedParsed = MemorySearch.parseAnswer(
            "ANSWER: The review first chose cobalt packaging and later corrected it to amber.\nCITATIONS: 1, 3",
            evidenceCount: fixedEvidence.count
        )
        rec.expect(fixedParsed?.abstained == false && fixedParsed?.citations == [1, 3],
                   "parser should keep the valid fixed-query citations 1 and 3")
        if let parsed = fixedParsed {
            var citedRoundTripOK = true
            for number in parsed.citations {
                guard BUQChecks.validCitation(number, count: fixedEvidence.count) else {
                    citedRoundTripOK = false
                    continue
                }
                let item = fixedEvidence[number - 1]
                guard item.hit.source.id == sentinel.meeting.id,
                      item.hit.title == BUQContract.expectedMeetingTitle,
                      let segmentID = item.hit.segmentID,
                      let segment = sentinel.meeting.segments.first(where: { $0.id == segmentID }),
                      segment.text == item.sourceText else {
                    citedRoundTripOK = false
                    continue
                }
            }
            rec.expect(citedRoundTripOK, "fixed citation numbers should map back to the exact sentinel transcript segments")
        }
        rec.expect(MemorySearch.parseAnswer(
            "ANSWER: Bad citation.\nCITATIONS: \(fixedEvidence.count + 1)",
            evidenceCount: fixedEvidence.count
        ) == nil, "out-of-range fixed citation should be rejected")

        // MARK: Fixed note-only query and notes/transcript separation

        let noteOutcome = snapshot.outcome(query: BUQContract.noteQuery, filters: .none)
        let noteHits = noteOutcome.hits
        rec.expect(noteHits.count == 1,
                   "note-only query \"\(BUQContract.noteQuery)\" should match exactly one note (got \(noteHits.count))")
        rec.expect(noteOutcome.browseHits.isEmpty, "unfiltered note-only query should not emit browse rows")
        if let hit = noteHits.first {
            var isNoteKind = false
            if case .note = hit.source.kind { isNoteKind = true }
            rec.expect(isNoteKind
                        && hit.source.id == sentinel.note.id
                        && hit.title == BUQContract.expectedNoteTitle
                        && hit.segmentID == nil
                        && hit.locale == nil
                        && hit.timestamp != nil,
                       "note-only contract query should return the unique \"\(BUQContract.expectedNoteTitle)\" note hit with note-only shape")
            rec.expect(!MemorySearch.isTranscriptHit(hit), "note hit must not be classified as a transcript hit")
            rec.expect(hit.text.lowercased().contains("saffron") || hit.text.lowercased().contains("follow-up"),
                       "note hit excerpt should contain the note-only marker")
        }
        rec.expect(MemorySearch.evidence(from: noteHits, meetings: meetings).isEmpty,
                   "note-only hits must never become Ask evidence")

        var notesOnly = SearchFilters.none
        notesOnly.sources = .notes
        var meetingsOnly = SearchFilters.none
        meetingsOnly.sources = .meetings
        rec.expect(snapshot.outcome(query: BUQContract.noteQuery, filters: notesOnly).hits == noteHits,
                   "notes-only filter should keep the note hit for the note-only query")
        rec.expect(snapshot.outcome(query: BUQContract.noteQuery, filters: meetingsOnly).hits.isEmpty,
                   "meetings-only filter should exclude the note-only query")
        rec.expect(snapshot.outcome(query: BUQContract.transcriptQuery, filters: meetingsOnly).hits == fixedHits,
                   "meetings-only filter should keep the fixed transcript hits")
        rec.expect(snapshot.outcome(query: BUQContract.transcriptQuery, filters: notesOnly).hits.isEmpty,
                   "notes-only filter should exclude the fixed transcript query")

        let combined = noteHits + fixedHits
        let combinedEvidence = MemorySearch.evidence(from: combined, meetings: meetings)
        rec.expect(combinedEvidence.count == min(MemorySearch.evidenceLimit, fixedHits.count)
                    && combinedEvidence.allSatisfy { $0.hit.source.kind == .meeting && $0.hit.segmentID != nil },
                   "Ask evidence built from mixed note+transcript hits should contain transcript hits only")
        rec.expect(combinedEvidence.first?.hit == fixedHits.first,
                   "Ask evidence should skip the leading note hit and start with the top transcript hit")
        rec.expect(combinedEvidence.enumerated().allSatisfy { $0.element.number == $0.offset + 1 },
                   "combined Ask evidence should be renumbered contiguously")
        let combinedPrompt = MemorySearch.askPrompt(question: "What was the packaging plan?", evidence: combinedEvidence)
        rec.expect(!combinedPrompt.lowercased().contains("saffron") && !combinedPrompt.lowercased().contains("dry-run plan"),
                   "Ask prompt built from mixed hits must not include note text")

        // MARK: Missing-evidence contract

        let missingOutcome = snapshot.outcome(query: BUQContract.missingQuery, filters: .none)
        rec.expect(missingOutcome.hits.isEmpty && missingOutcome.browseHits.isEmpty,
                   "missing-evidence query \"\(BUQContract.missingQuery)\" should return zero hits for unfiltered search")
        rec.expect(MemorySearch.evidence(from: missingOutcome.hits, meetings: meetings).isEmpty,
                   "missing-evidence query should yield no Ask evidence")
        let missingQuestion = "What did we decide about obsidian telemetry?"
        let missingPrompt = MemorySearch.askPrompt(question: missingQuestion, evidence: [])
        rec.expect(missingPrompt.contains("Question: \(missingQuestion)")
                    && missingPrompt.contains("Insufficient evidence")
                    && missingPrompt.contains("CITATIONS:"),
                   "empty-evidence Ask prompt should keep the question and explicit abstention rule")
        let abstained = MemorySearch.parseAnswer("ANSWER: Insufficient evidence", evidenceCount: 3)
        rec.expect(abstained?.abstained == true && abstained?.citations.isEmpty == true,
                   "parser should recognize explicit abstention")
        rec.expect(MemorySearch.parseAnswer("ANSWER: Something.\nCITATIONS: 1", evidenceCount: 0) == nil,
                   "no evidence means no grounded answer can be parsed")

        // MARK: Sampled per-meeting retrieval, citation, spotter, extractive, note checks

        let sampleIndices = BUQChecks.sampleIndices(count: count, maxSamples: BUQContract.maxSamplesPerScale)
        var sampledQueryCount = 0
        var sampledCitationCount = 0
        var sampledSpotterCount = 0
        var sampledExtractiveCount = 0

        for sampleIndex in sampleIndices {
            let c = cases[sampleIndex]
            let meeting = c.meeting
            let segments = meeting.segments
            guard segments.count == BUQContract.linesPerMeeting else { continue }
            let segmentByID = Dictionary(segments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

            func verifyTranscriptQuery(
                _ query: String,
                slot: Int,
                expectedID: String,
                extraNeedle: String,
                question: String
            ) -> (top: SearchHit?, evidence: [AskEvidence]) {
                sampledQueryCount += 1
                let outcome = snapshot.outcome(query: query, filters: .none)
                let hits = outcome.hits
                rec.expect(!hits.isEmpty, "[\(c.index)] query \"\(query)\" should return hits")
                guard let top = hits.first else { return (nil, []) }
                let expectedText = segments[slot].text
                rec.expect(top.source.kind == .meeting
                            && top.source.id == meeting.id
                            && top.title == meeting.title
                            && top.segmentID == expectedID
                            && top.locale == c.locale,
                           "[\(c.index)] query \"\(query)\" should rank the expected transcript line first (got \(top.title) / \(top.segmentID ?? "record"))")
                rec.expect(top.text.lowercased().contains(extraNeedle.lowercased()),
                           "[\(c.index)] top excerpt for \"\(query)\" should contain \"\(extraNeedle)\"")
                rec.expect(outcome.browseHits.isEmpty,
                           "[\(c.index)] unfiltered query \"\(query)\" should not emit browse fallback rows")

                let evidence = MemorySearch.evidence(from: hits, meetings: meetings)
                rec.expect(evidence.first?.number == 1
                            && evidence.first?.hit == top
                            && evidence.first?.sourceText == expectedText,
                           "[\(c.index)] evidence #1 for \"\(query)\" should round-trip the top hit verbatim")
                rec.expect(!evidence.isEmpty && evidence.count <= MemorySearch.evidenceLimit,
                           "[\(c.index)] evidence for \"\(query)\" should be non-empty and bounded")
                if !evidence.isEmpty {
                    rec.expect(MemorySearch.validate(evidence, meetings: meetings).allSatisfy { $0 },
                               "[\(c.index)] evidence for \"\(query)\" should validate as current")
                    var evidenceOK = true
                    for item in evidence {
                        guard item.hit.source.kind == .meeting,
                              let segmentID = item.hit.segmentID,
                              let owner = meetings.first(where: { $0.id == item.hit.source.id }),
                              let segment = owner.segments.first(where: { $0.id == segmentID }),
                              segment.text == item.sourceText else {
                            evidenceOK = false
                            continue
                        }
                    }
                    rec.expect(evidenceOK, "[\(c.index)] evidence for \"\(query)\" should contain only verbatim transcript segments")

                    let prompt = MemorySearch.askPrompt(question: question, evidence: evidence)
                    let promptHasText = evidence.first.map { prompt.contains($0.sourceText) } ?? false
                    rec.expect(prompt.contains("Question: \(question)")
                                && prompt.contains("[1]")
                                && prompt.contains("CITATIONS:")
                                && promptHasText,
                               "[\(c.index)] Ask prompt for \"\(query)\" should include the question, numbered evidence and rules")
                    sampledCitationCount += 1
                    let parsed = MemorySearch.parseAnswer(
                        "ANSWER: Grounded in the cited transcript line.\nCITATIONS: 1",
                        evidenceCount: evidence.count
                    )
                    rec.expect(parsed?.abstained == false && parsed?.citations == [1],
                               "[\(c.index)] citation round-trip for \"\(query)\" should accept citation 1")
                    if let citation = parsed?.citations.first, BUQChecks.validCitation(citation, count: evidence.count) {
                        let item = evidence[citation - 1]
                        let citedSegment = item.hit.segmentID.flatMap { segmentByID[$0] }
                        rec.expect(item.hit.source.id == meeting.id
                                    && item.hit.segmentID == expectedID
                                    && citedSegment?.text == item.sourceText,
                                   "[\(c.index)] citation 1 for \"\(query)\" should map back to the expected transcript segment")
                    }
                    rec.expect(MemorySearch.parseAnswer(
                        "ANSWER: Out of range.\nCITATIONS: \(evidence.count + 1)",
                        evidenceCount: evidence.count
                    ) == nil, "[\(c.index)] invalid citation for \"\(query)\" should be rejected")
                }
                return (top, evidence)
            }

            // 1. Middle proposal.
            _ = verifyTranscriptQuery(
                c.proposalQuery,
                slot: BUQContract.slotProposal,
                expectedID: c.proposalSegmentID,
                extraNeedle: c.ticket,
                question: "What was proposed for \(c.ticket)?"
            )
            // 2. Late corrected decision.
            let correctionResult = verifyTranscriptQuery(
                c.correctionQuery,
                slot: BUQContract.slotCorrection,
                expectedID: c.correctionSegmentID,
                extraNeedle: c.finalColor,
                question: "What was the corrected decision for \(c.ticket)?"
            )
            rec.expect(correctionResult.top?.segmentID == c.correctionSegmentID
                        && correctionResult.top?.segmentID != c.initialDecisionSegmentID,
                       "[\(c.index)] corrected-decision query should rank the correction above the initial decision")
            if let correctedSource = correctionResult.evidence.first?.sourceText.lowercased() {
                rec.expect(correctedSource.contains(c.finalColor.lowercased())
                            && correctedSource.contains(c.initialColor.lowercased())
                            && correctedSource.contains(c.ticket.lowercased()),
                           "[\(c.index)] corrected-decision evidence should state the final and initial colors explicitly")
            } else {
                rec.expect(false, "[\(c.index)] corrected-decision query should produce evidence for the correction line")
            }
            // 3. Rumor distractor.
            _ = verifyTranscriptQuery(
                c.rumorQuery,
                slot: BUQContract.slotRumor,
                expectedID: c.rumorSegmentID,
                extraNeedle: c.rumorColor,
                question: "What did the team say about \(c.rumorColor) packaging for \(c.ticket)?"
            )
            // 4. Explicit owner/deadline.
            _ = verifyTranscriptQuery(
                c.ownerQuery,
                slot: BUQContract.slotOwner,
                expectedID: c.ownerSegmentID,
                extraNeedle: "checklist",
                question: "Who owns the \(c.ticket) checklist?"
            )

            // 5. Per-meeting missing-evidence query (sampled).
            sampledQueryCount += 1
            let missingCaseOutcome = snapshot.outcome(query: c.missingQuery, filters: .none)
            rec.expect(missingCaseOutcome.hits.isEmpty && missingCaseOutcome.browseHits.isEmpty,
                       "[\(c.index)] missing-evidence query \"\(c.missingQuery)\" should return zero hits")
            rec.expect(MemorySearch.evidence(from: missingCaseOutcome.hits, meetings: meetings).isEmpty,
                       "[\(c.index)] missing-evidence query should yield no evidence")

            // 6. Mixed note/transcript color query for separation.
            sampledQueryCount += 1
            let mixedHits = snapshot.outcome(query: c.mixedNoteQuery, filters: .none, limit: 128).hits
            let ourNoteHits = mixedHits.filter { hit in
                if case .note = hit.source.kind { return hit.source.id == c.note.id }
                return false
            }
            rec.expect(ourNoteHits.count == 1,
                       "[\(c.index)] mixed color query \"\(c.mixedNoteQuery)\" should include the linked note hit")
            if let noteHit = ourNoteHits.first {
                rec.expect(noteHit.title == c.note.title
                            && noteHit.segmentID == nil
                            && noteHit.locale == nil
                            && noteHit.timestamp != nil,
                           "[\(c.index)] linked note hit should keep note-only search shape")
            }
            var hitShapesOK = true
            for hit in mixedHits {
                switch hit.source.kind {
                case .note:
                    if hit.segmentID != nil || hit.locale != nil || hit.timestamp == nil { hitShapesOK = false }
                case .meeting:
                    if hit.segmentID == nil || hit.locale == nil { hitShapesOK = false }
                }
            }
            rec.expect(hitShapesOK, "[\(c.index)] mixed query hits should keep note and transcript shapes distinct")
            let transcriptHitCount = mixedHits.filter { $0.source.kind == .meeting && $0.segmentID != nil }.count
            let mixedEvidence = MemorySearch.evidence(from: mixedHits, meetings: meetings)
            rec.expect(mixedEvidence.count == min(MemorySearch.evidenceLimit, transcriptHitCount)
                        && mixedEvidence.allSatisfy { $0.hit.source.kind == .meeting && $0.hit.segmentID != nil },
                       "[\(c.index)] evidence from mixed hits should include only transcript hits, bounded by the evidence limit")
            sampledCitationCount += 1

            // Extractive summary: verbatim, chronological, bounded, deterministic.
            sampledExtractiveCount += 1
            let summary = ExtractiveSummarizer.summarize(
                segments: meeting.chronologicalSegments,
                embed: embedder,
                lambda: ExtractiveSummarizer.defaultLambda,
                maxBullets: 8
            )
            rec.expect(!summary.isEmpty
                        && summary.selectedCount == summary.bullets.count
                        && summary.bullets.count <= 8
                        && summary.candidateCount >= summary.selectedCount,
                       "[\(c.index)] extractive summary should be non-empty, chronological-bounded and consistent")
            rec.expect(summary.bullets.map(\.startSeconds) == summary.bullets.map(\.startSeconds).sorted(),
                       "[\(c.index)] extractive bullets should be in chronological order")
            var bulletsOK = true
            var seenBulletIDs = Set<String>()
            for bullet in summary.bullets {
                let parts = bullet.segmentIDs.compactMap { segmentByID[$0] }
                if parts.count != bullet.segmentIDs.count || parts.isEmpty { bulletsOK = false; continue }
                if bullet.text != parts.map(\.text).joined(separator: " ") { bulletsOK = false }
                if bullet.locale != parts[0].locale
                    || bullet.timestamp != parts[0].timestamp
                    || bullet.startSeconds != parts[0].timing?.start { bulletsOK = false }
                if !seenBulletIDs.insert(bullet.id).inserted { bulletsOK = false }
            }
            rec.expect(bulletsOK, "[\(c.index)] extractive bullets should cite verbatim transcript text with unique stable ids")
            let repeatedSummary = ExtractiveSummarizer.summarize(
                segments: meeting.chronologicalSegments,
                embed: embedder,
                lambda: ExtractiveSummarizer.defaultLambda,
                maxBullets: 8
            )
            rec.expect(repeatedSummary == summary, "[\(c.index)] extractive summary should be deterministic")

            // Commitment spotting and action-item mapping.
            sampledSpotterCount += 1
            let spotted = CommitmentSpotter.spot(
                in: meeting.chronologicalSegments,
                referenceDate: meeting.createdAt,
                calendar: calendar
            )
            let decisions = spotted.filter { $0.type == .decision }
            let actions = spotted.filter { $0.type == .action }
            rec.expect(decisions.count == 2 && actions.count == 1 && spotted.count == 3,
                       "[\(c.index)] spotter should find exactly 2 decisions and 1 action (got \(decisions.count) decisions, \(actions.count) actions, \(spotted.count) total)")
            if decisions.count == 2 {
                let first = decisions[0]
                let last = decisions[1]
                rec.expect(first.segmentID == c.initialDecisionSegmentID
                            && first.text == segments[BUQContract.slotInitialDecision].text
                            && last.segmentID == c.correctionSegmentID
                            && last.text == segments[BUQContract.slotCorrection].text,
                           "[\(c.index)] spotted decisions should be the initial late decision followed by the correction")
                rec.expect(!first.owner.isGrounded && !last.owner.isGrounded
                            && first.ownerLabel == nil && last.ownerLabel == nil,
                           "[\(c.index)] decisions should not be assigned an owner")
            }
            if actions.count == 1, let action = actions.first {
                rec.expect(action.segmentID == c.ownerSegmentID
                            && action.text == segments[BUQContract.slotOwner].text,
                           "[\(c.index)] spotted action should cite the explicit owner/deadline line")
                rec.expect(action.owner.isGrounded && action.ownerLabel == c.ownerName,
                           "[\(c.index)] action owner should be the explicit name \(c.ownerName)")
                let dueText = action.dueText
                let dueGrounded = dueText.map { segments[BUQContract.slotOwner].text.lowercased().contains($0.lowercased()) } ?? false
                rec.expect(dueText != nil && action.dueDate != nil && dueGrounded,
                           "[\(c.index)] action deadline should have a grounded date and verbatim due span")
            }
            let plannedItems = SpottedActionItemPlanner.items(from: spotted)
            rec.expect(plannedItems.count == 1,
                       "[\(c.index)] action-item planner should emit exactly the one action (decisions excluded)")
            if let item = plannedItems.first {
                let ownerLine = segments[BUQContract.slotOwner].text
                rec.expect(item.sourceID == c.ownerSegmentID
                            && item.sourceText == ownerLine
                            && item.evidence == ownerLine
                            && item.text == ownerLine
                            && item.owner == c.ownerName
                            && item.due != nil
                            && item.assignment == .others
                            && !item.confirmed,
                           "[\(c.index)] action item should stay verbatim, grounded in the owner line, unconfirmed and assigned to others")
            }
        }

        // MARK: DayRecap reuse / rebuild / removal (every meeting)

        let dayKeys = DayRecapPlanner.dayKeys(in: meetings, calendar: calendar)
        let expectedDayCount = 1 + (count - 1 + BUQContract.meetingsPerDay - 1) / BUQContract.meetingsPerDay
        rec.expect(dayKeys.count == expectedDayCount,
                   "expected \(expectedDayCount) local days across \(count) meetings (got \(dayKeys.count))")
        rec.expect(dayKeys.count <= DayRecapPlanner.maximumAutomaticDays,
                   "all fixture days (\(dayKeys.count)) should fit automatic recap refresh (\(DayRecapPlanner.maximumAutomaticDays))")
        let sentinelDayKey = DayRecapCalendar.dayKey(for: sentinel.meeting.createdAt, calendar: calendar)
        rec.expect(dayKeys.contains(sentinelDayKey), "sentinel day key should be present")
        let sentinelDayMeetings = DayRecapPlanner.meetings(meetings, on: sentinelDayKey, calendar: calendar)
        rec.expect(sentinelDayMeetings.map(\.id) == [sentinel.meeting.id],
                   "the sentinel meeting should be alone on its local day so delete removes that day")

        let firstRefresh = DayRecapPlanner.refresh(
            existing: [],
            meetings: meetings,
            pendingByDay: [:],
            preferences: .standard,
            languagePreference: .auto,
            calendar: calendar,
            now: BUQContract.fixedNow,
            maximumDays: DayRecapPlanner.maximumAutomaticDays,
            membershipIndex: nil
        )
        rec.expect(firstRefresh.rebuiltDayKeys.count == expectedDayCount && firstRefresh.recaps.count == expectedDayCount,
                   "initial recap refresh should build every day (\(expectedDayCount))")
        rec.expect(firstRefresh.removedDayKeys.isEmpty && !firstRefresh.didTrim && firstRefresh.didChange,
                   "initial recap refresh should only rebuild, with no removals or trim")
        rec.expect(firstRefresh.parsedMembershipCount == count,
                   "initial recap refresh should parse membership for all \(count) meetings (got \(firstRefresh.parsedMembershipCount))")
        rec.expect(firstRefresh.membershipIndex?.entries.count == count,
                   "initial recap refresh should return membership entries for every meeting")
        rec.expect(Set(firstRefresh.recaps.map(\.dayKey)) == Set(dayKeys),
                   "initial recaps should cover exactly the fixture day keys")
        let totalIncluded = firstRefresh.recaps.reduce(0) { $0 + $1.coverage.includedMeetingCount }
        let totalEligible = firstRefresh.recaps.reduce(0) { $0 + $1.coverage.eligibleMeetingCount }
        let totalPending = firstRefresh.recaps.reduce(0) { $0 + $1.coverage.pendingMeetingCount }
        rec.expect(totalIncluded == count && totalEligible == count && totalPending == 0,
                   "every meeting should be included in exactly one complete day recap (included \(totalIncluded), eligible \(totalEligible), pending \(totalPending))")
        rec.expect(firstRefresh.recaps.allSatisfy {
            $0.coverage.isComplete && $0.coverage.note == nil && !$0.meetingIDs.isEmpty && !$0.inputKey.isEmpty
        }, "each day recap should report complete coverage with a non-empty input key and meeting list")
        rec.expect(Set(firstRefresh.recaps.flatMap(\.meetingIDs)).count == count,
                   "each meeting should appear in exactly one day's recap")
        if let sentinelRecap = firstRefresh.recaps.first(where: { $0.dayKey == sentinelDayKey }) {
            rec.expect(sentinelRecap.meetingIDs == [sentinel.meeting.id],
                       "sentinel day recap should contain only the sentinel meeting")
            let initialText = sentinel.meeting.segments[BUQContract.slotInitialDecision].text
            let correctionText = sentinel.meeting.segments[BUQContract.slotCorrection].text
            let ownerText = sentinel.meeting.segments[BUQContract.slotOwner].text
            rec.expect(sentinelRecap.text.contains(initialText.lowercased()) || sentinelRecap.text.contains(initialText),
                       "sentinel recap should include the late initial decision verbatim")
            rec.expect(sentinelRecap.text.contains(correctionText),
                       "sentinel recap should include the late corrected decision verbatim")
            rec.expect(sentinelRecap.text.contains(ownerText),
                       "sentinel recap should include the explicit owner/deadline action verbatim")
            if let firstRange = sentinelRecap.text.range(of: initialText),
               let secondRange = sentinelRecap.text.range(of: correctionText) {
                rec.expect(firstRange.lowerBound < secondRange.lowerBound,
                           "sentinel recap should show the initial decision before the later correction")
            } else {
                rec.expect(false, "sentinel recap should contain both decision ranges for ordering check")
            }
            rec.expect(sentinelRecap.coveredSegmentIDs.contains(sentinel.correctionSegmentID)
                        && sentinelRecap.coveredSegmentIDs.contains(sentinel.initialDecisionSegmentID)
                        && sentinelRecap.coveredSegmentIDs.contains(sentinel.ownerSegmentID),
                       "sentinel recap coveredSegmentIDs should cite both decisions and the action line")
        } else {
            rec.expect(false, "sentinel day recap should exist after the initial refresh")
        }

        let secondRefresh = DayRecapPlanner.refresh(
            existing: firstRefresh.recaps,
            meetings: meetings,
            pendingByDay: [:],
            preferences: .standard,
            languagePreference: .auto,
            calendar: calendar,
            now: BUQContract.fixedNow.addingTimeInterval(3_600),
            maximumDays: DayRecapPlanner.maximumAutomaticDays,
            membershipIndex: firstRefresh.membershipIndex
        )
        rec.expect(secondRefresh.rebuiltDayKeys.isEmpty && secondRefresh.removedDayKeys.isEmpty
                    && !secondRefresh.didTrim && !secondRefresh.didChange,
                   "second identical recap refresh should rebuild nothing and keep every recap")
        rec.expect(secondRefresh.parsedMembershipCount == 0,
                   "second recap refresh should reuse cached membership for every meeting (got \(secondRefresh.parsedMembershipCount) parsed)")
        rec.expect(secondRefresh.recaps == firstRefresh.recaps,
                   "second recap refresh should keep byte-identical recaps, including generatedAt")

        // Edit the sentinel's corrected decision line: one day rebuilds, the rest are reused.
        let editedCorrectionText = BUQContract.sentinelEditedCorrection
        guard let editedSentinelMeeting = BUQChecks.replacingSegment(
            in: sentinel.meeting,
            segmentID: sentinel.correctionSegmentID,
            with: editedCorrectionText
        ) else {
            throw BUQError("could not build the edited sentinel meeting")
        }
        var editedMeetings = meetings
        editedMeetings[0] = editedSentinelMeeting

        let thirdRefresh = DayRecapPlanner.refresh(
            existing: secondRefresh.recaps,
            meetings: editedMeetings,
            pendingByDay: [:],
            preferences: .standard,
            languagePreference: .auto,
            calendar: calendar,
            now: BUQContract.fixedNow.addingTimeInterval(7_200),
            maximumDays: DayRecapPlanner.maximumAutomaticDays,
            membershipIndex: secondRefresh.membershipIndex
        )
        rec.expect(thirdRefresh.rebuiltDayKeys == [sentinelDayKey],
                   "editing the sentinel transcript should rebuild exactly the sentinel day (got \(thirdRefresh.rebuiltDayKeys))")
        rec.expect(thirdRefresh.removedDayKeys.isEmpty && !thirdRefresh.didTrim && thirdRefresh.didChange,
                   "edit refresh should not remove or trim recaps")
        rec.expect(thirdRefresh.parsedMembershipCount == 1,
                   "edit refresh should re-parse membership for only the edited meeting (got \(thirdRefresh.parsedMembershipCount))")
        rec.expect(thirdRefresh.recaps.count == expectedDayCount,
                   "edit refresh should keep the number of day recaps")
        if let editedRecap = thirdRefresh.recaps.first(where: { $0.dayKey == sentinelDayKey }) {
            rec.expect(editedRecap.text.contains(editedCorrectionText),
                       "edited day's recap should be rebuilt from the corrected transcript text")
            rec.expect(editedRecap.inputKey != firstRefresh.recaps.first(where: { $0.dayKey == sentinelDayKey })?.inputKey,
                       "edited day's recap input key should change")
            rec.expect(editedRecap.generatedAt == BUQContract.fixedNow.addingTimeInterval(7_200),
                       "edited day's recap should be regenerated at the edit refresh time")
        } else {
            rec.expect(false, "edited sentinel day recap should exist after edit refresh")
        }
        let secondRecapsByDay = Dictionary(secondRefresh.recaps.map { ($0.dayKey, $0) }, uniquingKeysWith: { first, _ in first })
        var reusedAfterEdit = 0
        for recap in thirdRefresh.recaps where recap.dayKey != sentinelDayKey {
            if let old = secondRecapsByDay[recap.dayKey], old == recap { reusedAfterEdit += 1 }
        }
        rec.expect(reusedAfterEdit == expectedDayCount - 1,
                   "edit refresh should reuse every other day's recap unchanged (\(reusedAfterEdit) of \(expectedDayCount - 1))")

        // Delete the sentinel (it is alone on its day): that day's recap is removed.
        let deletedMeetings = editedMeetings.filter { $0.id != sentinel.meeting.id }
        let fourthRefresh = DayRecapPlanner.refresh(
            existing: thirdRefresh.recaps,
            meetings: deletedMeetings,
            pendingByDay: [:],
            preferences: .standard,
            languagePreference: .auto,
            calendar: calendar,
            now: BUQContract.fixedNow.addingTimeInterval(10_800),
            maximumDays: DayRecapPlanner.maximumAutomaticDays,
            membershipIndex: thirdRefresh.membershipIndex
        )
        rec.expect(fourthRefresh.removedDayKeys == [sentinelDayKey],
                   "deleting the sentinel meeting should remove its now-empty day recap (got \(fourthRefresh.removedDayKeys))")
        rec.expect(fourthRefresh.rebuiltDayKeys.isEmpty && !fourthRefresh.didTrim && fourthRefresh.didChange,
                   "delete refresh should only remove the emptied day and leave other days untouched")
        rec.expect(fourthRefresh.parsedMembershipCount == 0,
                   "delete refresh should reuse cached membership for all remaining meetings (got \(fourthRefresh.parsedMembershipCount))")
        rec.expect(fourthRefresh.recaps.count == expectedDayCount - 1
                    && !fourthRefresh.recaps.contains(where: { $0.dayKey == sentinelDayKey }),
                   "delete refresh should drop exactly the emptied day's recap")
        let thirdRecapsByDay = Dictionary(thirdRefresh.recaps.map { ($0.dayKey, $0) }, uniquingKeysWith: { first, _ in first })
        var reusedAfterDelete = 0
        for recap in fourthRefresh.recaps {
            if let old = thirdRecapsByDay[recap.dayKey], old == recap { reusedAfterDelete += 1 }
        }
        rec.expect(reusedAfterDelete == expectedDayCount - 1,
                   "delete refresh should reuse every surviving day's recap unchanged (\(reusedAfterDelete) of \(expectedDayCount - 1))")

        // MARK: Evidence staleness after edit, rename and delete

        rec.expect(!fixedEvidence.isEmpty && MemorySearch.validate(fixedEvidence, meetings: meetings).allSatisfy { $0 },
                   "fixed meeting evidence should validate before edits")
        let editedValidation = MemorySearch.validate(fixedEvidence, meetings: editedMeetings)
        let editedEvidenceIndex = fixedEvidence.firstIndex { $0.hit.segmentID == sentinel.correctionSegmentID }
        let editedEvidenceStale = editedEvidenceIndex.map {
            editedValidation.indices.contains($0) && !editedValidation[$0]
        } ?? false
        rec.expect(editedValidation.count == fixedEvidence.count
                    && editedValidation.filter { !$0 }.count == 1
                    && editedEvidenceStale,
                   "after editing only the correction line, only the evidence item citing that line should become stale")
        var renamedSentinel = sentinel.meeting
        renamedSentinel.title = "Renamed review"
        var renamedMeetings = meetings
        renamedMeetings[0] = renamedSentinel
        let renamedValidation = MemorySearch.validate(fixedEvidence, meetings: renamedMeetings)
        rec.expect(!renamedValidation.isEmpty && renamedValidation.allSatisfy { !$0 },
                   "every fixed evidence item should become stale after the meeting is renamed")
        let deletedValidation = MemorySearch.validate(fixedEvidence, meetings: deletedMeetings)
        rec.expect(!deletedValidation.isEmpty && deletedValidation.allSatisfy { !$0 },
                   "every fixed evidence item should become stale after the meeting is deleted")

        // Editing the sentinel also changes what the corrected-decision query finds.
        // Other sentinel lines still contain MGL-001 and notes elsewhere may
        // contain amber, so partial-term hits are expected. The correction
        // keeps its stable ID; a hit at that ID must contain current text.
        let editedCorrectionHits = MemorySearch.hits(
            query: sentinel.correctionQuery,
            meetings: editedMeetings,
            notes: notes
        )
        func isOldCorrection(_ hit: SearchHit) -> Bool {
            hit.source.id == sentinel.meeting.id
                && hit.segmentID == sentinel.correctionSegmentID
                && hit.text.localizedCaseInsensitiveContains(BUQContract.sentinelFinalColor)
        }
        rec.expect(!editedCorrectionHits.contains(where: isOldCorrection),
                   "after editing the sentinel correction, search must not return the old wording at its stable ID")
        rec.expect(!editedCorrectionHits.contains {
            $0.source.id == sentinel.meeting.id && $0.text.lowercased().contains("amber")
        }, "after editing the sentinel correction, no sentinel hit should still carry the replaced color")
        rec.expect(editedCorrectionHits.first.map { !isOldCorrection($0) } ?? true,
                   "after editing the sentinel correction, the old wording should not rank first")
        let editedSearchHits = SearchSnapshot(meetings: editedMeetings, notes: notes)
            .outcome(query: sentinel.correctionQuery, filters: .none).hits
        rec.expect(editedSearchHits == editedCorrectionHits && !editedSearchHits.contains(where: isOldCorrection),
                   "SearchSnapshot should agree that old sentinel correction evidence is gone after edit")
        let editedFixedHits = MemorySearch.hits(
            query: BUQContract.transcriptQuery,
            meetings: editedMeetings,
            notes: notes
        )
        rec.expect(editedFixedHits.contains {
            $0.source.id == sentinel.meeting.id && $0.segmentID == sentinel.correctionSegmentID
                && $0.text.localizedCaseInsensitiveContains("ivory")
        }, "search should retrieve the edited wording at the original stable segment ID")

        // Evidence from an unrelated meeting must stay valid through the edit and delete.
        if count > 1 {
            let otherCase = cases[1]
            let otherHits = SearchSnapshot(meetings: editedMeetings, notes: notes)
                .outcome(query: otherCase.correctionQuery, filters: .none).hits
            // Keep just the top hit so evidence is scoped to the unrelated
            // meeting even when partial-term hits from other records exist.
            let otherEvidence = MemorySearch.evidence(from: Array(otherHits.prefix(1)), meetings: editedMeetings)
            rec.expect(!otherEvidence.isEmpty
                        && otherEvidence.allSatisfy { $0.hit.source.id == otherCase.meeting.id }
                        && MemorySearch.validate(otherEvidence, meetings: editedMeetings).allSatisfy { $0 },
                       "evidence from an unrelated meeting should remain valid after the sentinel edit")
            rec.expect(!otherEvidence.isEmpty
                        && MemorySearch.validate(otherEvidence, meetings: deletedMeetings).allSatisfy { $0 },
                       "evidence from an unrelated meeting should remain valid after the sentinel deletion")
        }

        // MARK: Metrics

        let metrics = [
            "meetings: \(count) one-hour records (\(totalSegments) transcript segments), notes: \(notes.count) linked short notes",
            "sampled per-meeting checks: \(sampleIndices.count) of \(count) meetings; retrieval/note queries run: \(sampledQueryCount); citation/evidence round-trips: \(sampledCitationCount); spotter cases: \(sampledSpotterCount); extractive cases: \(sampledExtractiveCount)",
            "fixed transcript query hits: \(fixedHits.count) (all title \"\(BUQContract.expectedMeetingTitle)\"); fixed note-only hits: \(noteHits.count) (title \"\(BUQContract.expectedNoteTitle)\")",
            "day recap reuse: days=\(expectedDayCount), firstBuilt=\(firstRefresh.rebuiltDayKeys.count), firstParsed=\(firstRefresh.parsedMembershipCount), secondRebuilt=\(secondRefresh.rebuiltDayKeys.count), secondParsed=\(secondRefresh.parsedMembershipCount), editRebuilt=\(thirdRefresh.rebuiltDayKeys.count), editParsed=\(thirdRefresh.parsedMembershipCount), editReusedOtherDays=\(reusedAfterEdit), deleteRemoved=\(fourthRefresh.removedDayKeys.count), deleteReusedDays=\(reusedAfterDelete)",
            "edit/delete staleness: fixed evidence stale count after edit=\(editedValidation.filter { !$0 }.count)/\(fixedEvidence.count), all stale after rename=\(renamedValidation.allSatisfy { !$0 }), all stale after delete=\(deletedValidation.allSatisfy { !$0 }); old correction wording still returned after edit=\(editedCorrectionHits.contains(where: isOldCorrection))"
        ]
        return BUQScaleResult(checks: rec.total, failures: rec.failures, metrics: metrics)
    }
}
