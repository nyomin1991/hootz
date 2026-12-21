import Foundation

// Repeatable semantic-comparison harness for the unified meeting analysis
// (Build 47 comparison: Apple on-device, Qwen3 4B, Gemma 4 E2B, Qwen3.5 2B,
// native MLX Qwen3-4B-Instruct-2507 4-bit vs mixed 3-bit, later Core AI).
//
// Not part of the app target and never shipped. It reuses the shipping rule
// engine without modifying it:
//   * `MeetingSummaryEngine.summarizeUnified`     — live on-device backend
//   * `MeetingSummaryEngine.summarizeUnifiedChunks` — scripted model replies
//   * `UnifiedExtraction` + the deterministic merges in `MeetingSummary.swift`
//     do all parsing, grounding, speaker-suggestion, dedup and date checks
//   * `MeetingRecord.segments` / `MeetingSummarizer.chunks` build the same
//     prompt input the app uses (speaker labels, timestamps, chunking)
//
// Modes
//   scripted  each fixture's stored model reply is fed through the real
//             engine. No weights, no model, fully deterministic; proves the
//             fixtures and the scoring actually exercise the rule engine.
//   stress    the same replies plus two fabricated structured lines (evidence
//             that is not in the transcript). They must be rejected and must
//             never surface as a task or memory.
//   live      calls the real on-device backend (`--backend apple|qwen`) using
//             the FoundationModels SDK. Requires Xcode 27 on a Mac; see
//             prototype/semantic-qa.md for what this can and cannot
//             measure (it cannot run iPhone inference, load third-party
//             weights, or report an iPhone thermal state).
//
// Compile on a Mac with Xcode 27 (same source set as check-summary.swift):
//   xcrun swiftc -parse-as-library prototype/MeetingHistoryView.swift \
//     prototype/MemoryModels.swift prototype/MeetingMemories.swift \
//     prototype/MeetingSummary.swift prototype/ExtractiveSummarizer.swift \
//     prototype/CommitmentSpotter.swift prototype/CalendarEventSuggestion.swift \
//     prototype/semantic-qa.swift -o /tmp/hootz-semantic-qa
//   /tmp/hootz-semantic-qa --fixtures prototype/semantic-qa-fixtures.json --self-check
//
// Or use prototype/run-semantic-qa.sh, which compiles into a temp directory
// and forwards every argument.

@main
struct SemanticQA {
    // MARK: - Fixture schema

    struct FixtureFile: Codable {
        var schema: Int?
        var fixtures: [Fixture]
    }

    struct Fixture: Codable {
        /// Stable identifier used in reports and failure messages.
        var id: String
        var title: String
        /// What semantic behaviour this fixture is meant to separate.
        var focus: String?
        var locale: String
        /// "english" / "chinese" to pin the prompt language, nil for automatic.
        var language: String?
        /// "today" (default: today 09:00 local, so relative dates stay in the
        /// future whenever the harness runs) or an ISO-8601 instant.
        var recordedAt: String?
        /// Transcript lines, one string per line, optional "[4s] " stamps.
        var lines: [String]
        /// Anonymous speaker turns: which zero-based `lines` belong to which
        /// ordinal. Empty/absent means the transcript has no speaker labels.
        var turns: [Turn]?
        /// One stored model reply for the single-chunk fixture, in the unified
        /// map format (`SUMMARY:` plus A/P/E/M lines).
        var scriptedReply: String
        var expect: Expectations?
    }

    struct Turn: Codable {
        var ordinal: Int
        var lines: [Int]
    }

    struct Expectations: Codable {
        var actions: [ActionExpectation]?
        var people: [PersonExpectation]?
        var events: [EventExpectation]?
        var facts: [FactExpectation]?
        var maxCounts: CountLimits?
    }

    struct ActionExpectation: Codable {
        /// Verbatim evidence quote the surviving action must cite.
        var evidence: String
        var mustContainAnyOf: [String]?
        var mustContainAllOf: [String]?
        /// True when the cited line states no deadline, so a model-added due
        /// date is an unsupported detail.
        var mustNotHaveDue: Bool?
    }

    struct PersonExpectation: Codable {
        var name: String
        /// Expected `suggestedSpeakerOrdinal` (nil + expectNoOrdinal for "no
        /// speaker suggestion is supported").
        var expectedOrdinal: Int?
        var expectNoOrdinal: Bool?
    }

    struct EventExpectation: Codable {
        /// Verbatim date span the surviving event must carry.
        var dateText: String
        /// Any one of these in the synthesized title (e.g. the event noun).
        var mustContainAnyOf: [String]?
        var requireStartDate: Bool?
    }

    struct FactExpectation: Codable {
        /// Verbatim evidence quote the surviving memory must cite.
        var evidence: String
        /// Any one of these in the rewritten fact text.
        var mustContainAnyOf: [String]?
        var categories: [String]?
    }

    /// Upper bounds on surviving structured outputs. Anything above the bound
    /// is an extra the transcript does not support (the no-invention check).
    struct CountLimits: Codable {
        var actions: Int?
        var people: Int?
        var events: Int?
        var facts: Int?
    }

    // MARK: - Report schema

    struct OutputSnapshot: Codable {
        var summary: String?
        var actions: [ActionSnapshot]
        var people: [PersonSnapshot]
        var events: [EventSnapshot]
        var facts: [FactSnapshot]
    }

    struct ActionSnapshot: Codable {
        var text: String
        var evidence: String
        var sourceID: String
        var owner: String?
        var due: String?
        var owedTo: String?
    }

    struct PersonSnapshot: Codable {
        var displayName: String
        var relation: String
        var suggestedSpeakerOrdinal: Int?
        var evidenceSegmentIDs: [String]
    }

    struct EventSnapshot: Codable {
        var title: String
        var dateText: String
        var startDate: Date?
        var hasTime: Bool
        var sourceID: String
    }

    struct FactSnapshot: Codable {
        var text: String
        var category: String
        var evidence: String?
        var sourceID: String?
    }

    struct Counts: Codable {
        var actions: Int
        var people: Int
        var events: Int
        var facts: Int
        var rejectedLines: Int
        var producedChunks: Int
        var processedChunks: Int
        var totalChunks: Int
        var completeCoverage: Bool
    }

    struct CheckResult: Codable {
        var name: String
        var passed: Bool
        var detail: String
    }

    struct Checkpoint: Codable {
        var elapsedMilliseconds: Int
        var message: String
    }

    struct FixtureReport: Codable {
        var fixtureID: String
        var title: String
        var focus: String?
        var language: String
        var runIndex: Int
        /// Live mode only. True for the first real model call in this process.
        /// It is process order, not a measured cold-start duration.
        var firstModelCallInProcess: Bool?
        var issue: String?
        /// Live mode only: wall-clock for the whole unified call, including
        /// any weight load the engine performs inside it. Nil for scripted.
        var elapsedMilliseconds: Int?
        var checkpoints: [Checkpoint]
        var counts: Counts
        var checks: [CheckResult]
        var passed: Bool
        var outputs: OutputSnapshot
    }

    struct Report: Codable {
        var schema: Int
        var mode: String
        var backend: String?
        var modelLabel: String?
        var generatedAt: Date
        var platform: String
        var thermalState: String
        var lowPowerMode: Bool?
        var fixturesFile: String
        var runs: [FixtureReport]
    }

    struct QAError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: - Injected fabricated content (stress mode)

    /// Two structured lines whose quotes appear nowhere in any fixture line:
    /// one task and one memory. Both must be rejected at parse time.
    static let stressLines = [
        "A|1|Buy the team dinner|Alex||Friday|buy the team dinner",
        "M|1|interesting|The speaker owns a bakery.|owns a bakery"
    ]

    static let stressForbidden = ["team dinner", "buy the team dinner", "bakery", "owns a bakery"]

    // MARK: - Entry point

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("semantic-qa: \(error)\n".utf8))
            exit(2)
        }
    }

    static func printUsage() {
        print("""
        Usage: semantic-qa [options]
          --fixtures PATH    Fixture JSON (default: ./prototype/semantic-qa-fixtures.json)
          --mode MODE        scripted (default) | stress | live
          --self-check       Run scripted + stress; exit 1 if any check fails
          --backend NAME     Live backend: apple (default) | qwen
          --model-label TEXT Label recorded in the report, e.g. build47-Qwen3-4B
          --repeats N        Repeat every fixture N times (1...20) for run-order totals
          --json PATH        Write the full report as JSON
          --list             List fixture ids and exit
          --help             Show this help

        Scripted and stress modes call no model and report no timing. Live mode
        needs the FoundationModels SDK (Xcode 27 on a Mac); it never runs on an
        iPhone from this CLI and never downloads weights.
        """)
    }

    struct Options {
        var fixturesPath: String = FileManager.default.currentDirectoryPath + "/prototype/semantic-qa-fixtures.json"
        var mode: String = "scripted"
        var backend: String = "apple"
        var modelLabel: String?
        var repeats: Int = 1
        var jsonPath: String?
        var selfCheck: Bool = false
        var list: Bool = false
        var help: Bool = false

        static func parse(_ arguments: [String]) throws -> Options {
            var options = Options()
            var index = 1
            func value(_ flag: String) throws -> String {
                guard index + 1 < arguments.count else { throw QAError("missing value for \(flag)") }
                index += 1
                return arguments[index]
            }
            while index < arguments.count {
                let argument = arguments[index]
                switch argument {
                case "--fixtures":
                    options.fixturesPath = try value(argument)
                case "--mode":
                    options.mode = try value(argument).lowercased()
                case "--backend":
                    options.backend = try value(argument).lowercased()
                case "--model-label":
                    options.modelLabel = try value(argument)
                case "--repeats":
                    let raw = try value(argument)
                    guard let count = Int(raw), count > 0, count <= 20 else {
                        throw QAError("--repeats must be an integer from 1 to 20")
                    }
                    options.repeats = count
                case "--json":
                    options.jsonPath = try value(argument)
                case "--self-check":
                    options.selfCheck = true
                case "--list":
                    options.list = true
                case "--help", "-h":
                    options.help = true
                default:
                    throw QAError("unknown argument \(argument)")
                }
                index += 1
            }
            guard ["scripted", "stress", "live"].contains(options.mode) else {
                throw QAError("--mode must be scripted, stress, or live")
            }
            guard ["apple", "qwen"].contains(options.backend) else {
                throw QAError("--backend must be apple or qwen")
            }
            return options
        }
    }

    static func run() async throws {
        let options = try Options.parse(CommandLine.arguments)
        if options.help {
            printUsage()
            return
        }
        let fixturesURL = URL(fileURLWithPath: options.fixturesPath)
        guard FileManager.default.fileExists(atPath: fixturesURL.path) else {
            throw QAError("fixtures file not found: \(fixturesURL.path) — run from the repo root or pass --fixtures PATH")
        }
        let fixtureFile = try JSONDecoder().decode(FixtureFile.self, from: Data(contentsOf: fixturesURL))
        if options.list {
            for fixture in fixtureFile.fixtures {
                let focus = fixture.focus.map { " — \($0)" } ?? ""
                print("\(fixture.id)\t[\(fixture.locale)]\t\(fixture.title)\(focus)")
            }
            return
        }
        guard !fixtureFile.fixtures.isEmpty else {
            throw QAError("no fixtures in \(fixturesURL.path)")
        }

        let modes = options.selfCheck ? ["scripted", "stress"] : [options.mode]
        var reports: [Report] = []
        var liveCallCount = 0
        let thermal = thermalStateText()

        for mode in modes {
            var runs: [FixtureReport] = []
            for runIndex in 0..<options.repeats {
                for fixture in fixtureFile.fixtures {
                    let meeting = makeMeeting(fixture)
                    let segments = meeting.segments
                    let chunks = MeetingSummarizer.chunks(for: meeting)
                    let language = resolveLanguage(fixture, for: segments)
                    var elapsedMilliseconds: Int? = nil
                    var checkpoints: [Checkpoint] = []
                    var firstCall: Bool? = nil
                    let attempt: MeetingSummaryEngine.UnifiedAttempt

                    if mode == "live" {
                        #if canImport(FoundationModels)
                        let backend: SummaryBackend = options.backend == "qwen" ? .qwen3 : .appleIntelligence
                        let clock = ContinuousClock()
                        let started = clock.now
                        let recorder = CheckpointRecorder(started: started)
                        firstCall = liveCallCount == 0
                        liveCallCount += 1
                        attempt = await runLive(
                            meeting: meeting, chunks: chunks, language: language,
                            backend: backend, recorder: recorder
                        )
                        elapsedMilliseconds = milliseconds(from: started, to: clock.now)
                        checkpoints = recorder.snapshot()
                        #else
                        throw QAError("live mode needs the FoundationModels SDK (Xcode 27 on a Mac); this build supports --mode scripted and --mode stress")
                        #endif
                    } else {
                        let reply = mode == "stress"
                            ? fixture.scriptedReply + "\n" + stressLines.joined(separator: "\n")
                            : fixture.scriptedReply
                        attempt = await runScripted(
                            meeting: meeting, chunks: chunks, language: language, reply: reply
                        )
                    }

                    let checks = score(fixture: fixture, attempt: attempt, meeting: meeting, stress: mode == "stress")
                    let report = FixtureReport(
                        fixtureID: fixture.id,
                        title: fixture.title,
                        focus: fixture.focus,
                        language: String(describing: attempt.language),
                        runIndex: runIndex,
                        firstModelCallInProcess: firstCall,
                        issue: attempt.issue.map { String(describing: $0) },
                        elapsedMilliseconds: elapsedMilliseconds,
                        checkpoints: checkpoints,
                        counts: makeCounts(attempt: attempt, chunkCount: chunks.count),
                        checks: checks,
                        passed: checks.allSatisfy(\.passed),
                        outputs: snapshot(attempt)
                    )
                    runs.append(report)
                    printReport(report, options: options, thermal: thermal)
                }
            }
            reports.append(Report(
                schema: 1,
                mode: mode,
                backend: mode == "live" ? (options.backend == "qwen" ? "qwen3" : "appleIntelligence") : nil,
                modelLabel: options.modelLabel,
                generatedAt: Date(),
                platform: ProcessInfo.processInfo.operatingSystemVersionString,
                thermalState: thermal,
                lowPowerMode: lowPowerMode(),
                fixturesFile: fixturesURL.lastPathComponent,
                runs: runs
            ))
        }

        if let jsonPath = options.jsonPath {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(reports)
            let url = URL(fileURLWithPath: jsonPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            let count = reports.reduce(0) { $0 + $1.runs.count }
            print("\nWrote \(count) run record(s) to \(url.path)")
        }

        let runCount = reports.reduce(0) { $0 + $1.runs.count }
        let totalChecks = reports.reduce(0) { $0 + $1.runs.reduce(0) { $0 + $1.checks.count } }
        let passedChecks = reports.reduce(0) { $0 + $1.runs.reduce(0) { $0 + $1.checks.filter(\.passed).count } }
        let failedRuns = reports.reduce(0) { $0 + $1.runs.filter { !$0.passed }.count }
        print("\nSummary: \(passedChecks)/\(totalChecks) checks passed across \(runCount) run(s); \(failedRuns) run(s) with failures.")
        if failedRuns > 0 { exit(1) }
    }

    // MARK: - Fixture → meeting

    static func makeMeeting(_ fixture: Fixture) -> MeetingRecord {
        let locale = fixture.locale
        let pass = MeetingTranscriptPass(locale: locale, seconds: 30, text: fixture.lines.joined(separator: "\n"))
        var turns: [SpeakerTurn] = []
        for turn in fixture.turns ?? [] {
            let ids = turn.lines.map { TranscriptSegment.stableID(locale: locale, lineIndex: $0) }
            turns.append(SpeakerTurn(
                id: SpeakerTurn.stableID(ordinal: turn.ordinal, firstSegmentID: ids.first),
                ordinal: turn.ordinal,
                start: nil,
                end: nil,
                segmentIDs: ids
            ))
        }
        return MeetingRecord(
            id: UUID(),
            title: fixture.title,
            createdAt: resolveRecordedAt(fixture.recordedAt),
            passes: [pass],
            speakerTurns: turns.isEmpty ? nil : turns
        )
    }

    /// "today" anchors to today 09:00 local, so "tomorrow"/"明天" always resolve
    /// to a future day no matter what the wall clock says when the harness runs.
    static func resolveRecordedAt(_ raw: String?) -> Date {
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date())
        let token = (raw ?? "today").lowercased()
        if token == "today" {
            return calendar.date(byAdding: .hour, value: 9, to: day) ?? day
        }
        if let raw, let parsed = ISO8601DateFormatter().date(from: raw) {
            return parsed
        }
        return calendar.date(byAdding: .hour, value: 9, to: day) ?? day
    }

    static func resolveLanguage(
        _ fixture: Fixture, for segments: [TranscriptSegment]
    ) -> MeetingSummarizer.PromptLanguage {
        let override: MeetingSummarizer.PromptLanguage?
        switch fixture.language?.lowercased() {
        case "english": override = .english
        case "chinese": override = .chinese
        default: override = nil
        }
        return MeetingSummarizer.resolveLanguage(override, for: segments)
    }

    // MARK: - Backends

    static func runScripted(
        meeting: MeetingRecord,
        chunks: [[TranscriptSegment]],
        language: MeetingSummarizer.PromptLanguage,
        reply: String
    ) async -> MeetingSummaryEngine.UnifiedAttempt {
        return await MeetingSummaryEngine.summarizeUnifiedChunks(
            meeting: meeting,
            chunks: chunks,
            language: language,
            backend: .appleIntelligence,
            progress: .init()
        ) { prompt, _ in
            // Single-chunk fixtures never reach the prose reducer. If the
            // engine ever sends something without a transcript (for example a
            // reduce prompt), fail loudly instead of returning a map reply.
            guard prompt.contains("Transcript:") else {
                throw MeetingInferenceIssue.emptyReply
            }
            return reply
        }
    }

    #if canImport(FoundationModels)
    static func runLive(
        meeting: MeetingRecord,
        chunks: [[TranscriptSegment]],
        language: MeetingSummarizer.PromptLanguage,
        backend: SummaryBackend,
        recorder: CheckpointRecorder
    ) async -> MeetingSummaryEngine.UnifiedAttempt {
        let progress = MeetingSummaryEngine.ProgressSink(callback: { update in
            recorder.record(update)
        })
        return await MeetingSummaryEngine.summarizeUnified(
            meeting: meeting,
            chunks: chunks,
            language: language,
            backend: backend,
            progress: progress,
            outputs: .all
        )
    }
    #endif

    /// Captures the engine's own progress checkpoints with real elapsed time.
    /// Messages are the fixed, transcript-free labels the engine emits.
    final class CheckpointRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private let clock = ContinuousClock()
        private let started: ContinuousClock.Instant
        private var entries: [Checkpoint] = []

        init(started: ContinuousClock.Instant) {
            self.started = started
        }

        func record(_ progress: MeetingSummaryProgress) {
            let elapsed = SemanticQA.milliseconds(from: started, to: clock.now)
            let entry = Checkpoint(elapsedMilliseconds: elapsed, message: progress.message)
            lock.lock()
            entries.append(entry)
            lock.unlock()
        }

        func snapshot() -> [Checkpoint] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: end).components
        return Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Scoring

    /// Lowercase, collapse whitespace, trim outer punctuation.
    static func folded(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
    }

    static func score(
        fixture: Fixture,
        attempt: MeetingSummaryEngine.UnifiedAttempt,
        meeting: MeetingRecord,
        stress: Bool
    ) -> [CheckResult] {
        var checks: [CheckResult] = []
        func add(_ name: String, _ passed: Bool, _ detail: String) {
            checks.append(CheckResult(name: name, passed: passed, detail: detail))
        }

        add(
            "run-completed",
            attempt.issue == nil,
            attempt.issue.map { "issue: \($0)" } ?? "issue: none"
        )

        // Grounding invariants: true for every fixture and every backend, not
        // just the scripted replies. Whatever survives must point at a real
        // transcript line and quote it verbatim.
        var segmentByID: [String: TranscriptSegment] = [:]
        for segment in meeting.segments where segmentByID[segment.id] == nil {
            segmentByID[segment.id] = segment
        }
        var groundingProblems: [String] = []
        for item in attempt.items {
            guard let segment = segmentByID[item.sourceID] else {
                groundingProblems.append("action cites unknown segment \(item.sourceID)")
                continue
            }
            if item.evidence.isEmpty || !segment.text.contains(item.evidence) {
                groundingProblems.append("action evidence is not verbatim in the cited line: \"\(item.evidence)\"")
            }
            if item.sourceText != segment.text {
                groundingProblems.append("action sourceText differs from the cited line")
            }
        }
        for fact in attempt.facts {
            guard let segmentID = fact.source?.segmentID, let segment = segmentByID[segmentID] else {
                groundingProblems.append("memory has no cited meeting segment")
                continue
            }
            let evidence = fact.evidence ?? ""
            if evidence.isEmpty || !segment.text.contains(evidence) {
                groundingProblems.append("memory evidence is not verbatim in the cited line: \"\(evidence)\"")
            }
        }
        for event in attempt.events {
            guard let segment = segmentByID[event.sourceID] else {
                groundingProblems.append("event cites unknown segment \(event.sourceID)")
                continue
            }
            if event.dateText.isEmpty || !segment.text.contains(event.dateText) {
                groundingProblems.append("event dateText is not verbatim in the cited line: \"\(event.dateText)\"")
            }
        }
        for person in attempt.people {
            let cited = person.evidenceSegmentIDs.compactMap { segmentByID[$0] }
            if cited.isEmpty || cited.count != person.evidenceSegmentIDs.count {
                groundingProblems.append("person \(person.displayName) cites an unknown segment")
            } else if !cited.contains(where: { $0.text.localizedCaseInsensitiveContains(person.displayName) }) {
                groundingProblems.append("person \(person.displayName) is not named in the cited line(s)")
            }
            if let ordinal = person.suggestedSpeakerOrdinal,
               !(meeting.speakerTurns ?? []).contains(where: { $0.ordinal == ordinal }) {
                groundingProblems.append("person \(person.displayName) suggests unknown speaker ordinal \(ordinal)")
            }
            if person.suggestedSpeakerOrdinal != nil, person.relation != .mentioned {
                groundingProblems.append("person \(person.displayName) suggestion changes relation to \(person.relation.rawValue)")
            }
        }
        add(
            "grounding",
            groundingProblems.isEmpty,
            groundingProblems.isEmpty
                ? "every surviving quote, date and name is verbatim in a cited line"
                : groundingProblems.joined(separator: "; ")
        )

        // Fixture-specific semantic expectations.
        for expectation in fixture.expect?.actions ?? [] {
            let wanted = folded(expectation.evidence)
            guard let item = attempt.items.first(where: { folded($0.evidence) == wanted }) else {
                add("action:\(expectation.evidence)", false, "no surviving action cites evidence \"\(expectation.evidence)\"")
                continue
            }
            var problems: [String] = []
            let text = folded(item.text)
            for needle in expectation.mustContainAllOf ?? [] where !text.contains(folded(needle)) {
                problems.append("text lacks \"\(needle)\"")
            }
            if let any = expectation.mustContainAnyOf, !any.isEmpty,
               !any.contains(where: { text.contains(folded($0)) }) {
                problems.append("text lacks every one of \(any)")
            }
            if expectation.mustNotHaveDue == true, let due = item.due {
                problems.append("unexpected due \"\(due)\"")
            }
            add(
                "action:\(expectation.evidence)",
                problems.isEmpty,
                problems.isEmpty ? "text: \(item.text) [due=\(item.due ?? "none")]" : problems.joined(separator: "; ")
            )
        }

        for expectation in fixture.expect?.people ?? [] {
            let wanted = folded(expectation.name)
            guard let person = attempt.people.first(where: { folded($0.displayName) == wanted }) else {
                add("person:\(expectation.name)", false, "not found among surviving people")
                continue
            }
            var problems: [String] = []
            let ordinal = person.suggestedSpeakerOrdinal.map(String.init) ?? "none"
            if expectation.expectNoOrdinal == true {
                if person.suggestedSpeakerOrdinal != nil {
                    problems.append("unexpected suggested speaker ordinal \(ordinal)")
                }
            } else if let expected = expectation.expectedOrdinal, person.suggestedSpeakerOrdinal != expected {
                problems.append("suggested speaker ordinal \(ordinal), expected \(expected)")
            }
            add(
                "person:\(expectation.name)",
                problems.isEmpty,
                problems.isEmpty
                    ? "relation=\(person.relation.rawValue) suggestedOrdinal=\(ordinal)"
                    : problems.joined(separator: "; ")
            )
        }

        for expectation in fixture.expect?.events ?? [] {
            let wanted = folded(expectation.dateText)
            guard let event = attempt.events.first(where: { folded($0.dateText) == wanted }) else {
                add("event:\(expectation.dateText)", false, "no surviving event cites date \"\(expectation.dateText)\"")
                continue
            }
            var problems: [String] = []
            let title = folded(event.title)
            if let any = expectation.mustContainAnyOf, !any.isEmpty,
               !any.contains(where: { title.contains(folded($0)) }) {
                problems.append("title lacks every one of \(any)")
            }
            if (expectation.requireStartDate ?? true), event.startDate == nil {
                problems.append("startDate did not resolve")
            }
            let resolved = event.startDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
            add(
                "event:\(expectation.dateText)",
                problems.isEmpty,
                problems.isEmpty
                    ? "title=\"\(event.title)\" dateText=\"\(event.dateText)\" startDate=\(resolved)"
                    : problems.joined(separator: "; ")
            )
        }

        for expectation in fixture.expect?.facts ?? [] {
            let wanted = folded(expectation.evidence)
            guard let fact = attempt.facts.first(where: { folded($0.evidence ?? "") == wanted }) else {
                add("memory:\(expectation.evidence)", false, "no surviving memory cites evidence \"\(expectation.evidence)\"")
                continue
            }
            var problems: [String] = []
            let text = folded(fact.text)
            if let any = expectation.mustContainAnyOf, !any.isEmpty,
               !any.contains(where: { text.contains(folded($0)) }) {
                problems.append("text lacks every one of \(any)")
            }
            let category = String(describing: fact.category)
            if let allowed = expectation.categories, !allowed.isEmpty,
               !allowed.contains(where: { $0.caseInsensitiveCompare(category) == .orderedSame }) {
                problems.append("category \(category) not in \(allowed)")
            }
            add(
                "memory:\(expectation.evidence)",
                problems.isEmpty,
                problems.isEmpty ? "text: \(fact.text) [category=\(category)]" : problems.joined(separator: "; ")
            )
        }

        if let limits = fixture.expect?.maxCounts {
            let observed: [(String, Int, Int?)] = [
                ("actions", attempt.items.count, limits.actions),
                ("people", attempt.people.count, limits.people),
                ("events", attempt.events.count, limits.events),
                ("facts", attempt.facts.count, limits.facts)
            ]
            for (name, count, limit) in observed {
                guard let limit else { continue }
                add(
                    "no-extra:\(name)",
                    count <= limit,
                    "\(count) survived, at most \(limit) supported by this transcript"
                )
            }
        }

        // Stress mode: the injected fabricated lines must be counted as
        // rejected and their wording must never reach a surviving output.
        if stress {
            add(
                "invented-rejected",
                attempt.rejectedLineCount >= stressLines.count,
                "rejectedLineCount=\(attempt.rejectedLineCount), injected \(stressLines.count) fabricated line(s)"
            )
            let surviving = (attempt.items.map(\.text) + attempt.facts.map(\.text)).map(folded)
            let leaked = stressForbidden.filter { needle in
                surviving.contains(where: { $0.contains(folded(needle)) })
            }
            add(
                "invented-not-surfaced",
                leaked.isEmpty,
                leaked.isEmpty
                    ? "no fabricated action or memory survived"
                    : "fabricated wording survived: \(leaked.joined(separator: ", "))"
            )
        }

        return checks
    }

    // MARK: - Snapshots & console output

    static func makeCounts(
        attempt: MeetingSummaryEngine.UnifiedAttempt, chunkCount: Int
    ) -> Counts {
        Counts(
            actions: attempt.items.count,
            people: attempt.people.count,
            events: attempt.events.count,
            facts: attempt.facts.count,
            rejectedLines: attempt.rejectedLineCount,
            producedChunks: attempt.producedChunkCount,
            processedChunks: attempt.processedChunkCount,
            totalChunks: chunkCount,
            completeCoverage: attempt.coverage.isComplete
        )
    }

    static func snapshot(_ attempt: MeetingSummaryEngine.UnifiedAttempt) -> OutputSnapshot {
        OutputSnapshot(
            summary: attempt.summary,
            actions: attempt.items.map {
                ActionSnapshot(
                    text: $0.text, evidence: $0.evidence, sourceID: $0.sourceID,
                    owner: $0.owner, due: $0.due, owedTo: $0.owedTo
                )
            },
            people: attempt.people.map {
                PersonSnapshot(
                    displayName: $0.displayName, relation: $0.relation.rawValue,
                    suggestedSpeakerOrdinal: $0.suggestedSpeakerOrdinal,
                    evidenceSegmentIDs: $0.evidenceSegmentIDs
                )
            },
            events: attempt.events.map {
                EventSnapshot(
                    title: $0.title, dateText: $0.dateText, startDate: $0.startDate,
                    hasTime: $0.hasTime, sourceID: $0.sourceID
                )
            },
            facts: attempt.facts.map {
                FactSnapshot(
                    text: $0.text, category: String(describing: $0.category),
                    evidence: $0.evidence, sourceID: $0.source?.segmentID
                )
            }
        )
    }

    static func printReport(_ report: FixtureReport, options: Options, thermal: String) {
        let label = options.modelLabel.map { " model=\($0)" } ?? ""
        let verdict = report.passed ? "PASS" : "FAIL"
        print("\n== \(report.fixtureID) [\(report.language)] run \(report.runIndex + 1)\(label) — \(verdict) ==")
        if let focus = report.focus { print("   focus: \(focus)") }
        let c = report.counts
        var line = "   counts: actions=\(c.actions) people=\(c.people) events=\(c.events) facts=\(c.facts)"
        line += " rejected=\(c.rejectedLines) produced=\(c.producedChunks)/\(c.totalChunks)"
        line += " completeCoverage=\(c.completeCoverage)"
        if let elapsed = report.elapsedMilliseconds { line += " elapsedMs=\(elapsed)" }
        if let first = report.firstModelCallInProcess { line += " firstModelCallInProcess=\(first)" }
        line += " thermal=\(thermal)"
        print(line)
        if let issue = report.issue { print("   issue: \(issue)") }
        if !report.checkpoints.isEmpty {
            let marks = report.checkpoints.map { "\($0.elapsedMilliseconds)ms \($0.message)" }
            print("   checkpoints: " + marks.joined(separator: " | "))
        }
        for check in report.checks {
            print("   [\(check.passed ? "PASS" : "FAIL")] \(check.name): \(check.detail)")
        }
        let outputs = report.outputs
        if let summary = outputs.summary { print("   summary: \(summary.replacingOccurrences(of: "\n", with: " "))") }
        for action in outputs.actions {
            print("   task: \(action.text) [evidence=\"\(action.evidence)\" owner=\(action.owner ?? "none") due=\(action.due ?? "none")]")
        }
        for person in outputs.people {
            print("   person: \(person.displayName) relation=\(person.relation) suggestedOrdinal=\(person.suggestedSpeakerOrdinal.map(String.init) ?? "none")")
        }
        for event in outputs.events {
            let start = event.startDate.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
            print("   event: \(event.title) [dateText=\"\(event.dateText)\" startDate=\(start)]")
        }
        for fact in outputs.facts {
            print("   memory: \(fact.text) [category=\(fact.category) evidence=\"\(fact.evidence ?? "")\"]")
        }
    }

    // MARK: - Environment observations (reported, never guessed)

    static func thermalStateText() -> String {
        #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
        #else
        return "unavailable"
        #endif
    }

    static func lowPowerMode() -> Bool? {
        #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        return ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        return nil
        #endif
    }
}
