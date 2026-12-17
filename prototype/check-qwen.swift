import Foundation

// Host-side checks for R2 part A: the model-memory arbiter and the pure parts
// of the Qwen3 Ask generator. Foundation only — no MLX, no weights, no network.
//
//   xcrun swiftc -parse-as-library prototype/ModelMemoryArbiter.swift \
//     prototype/QwenAskModel.swift prototype/check-qwen.swift \
//     -o /tmp/hootz-check-qwen
//   /tmp/hootz-check-qwen
//
// What is covered here:
//   * arbiter lease/exclusion — two concurrent asks serialize, a transcription
//     lease makes an ask wait, an ask lease makes transcription wait, the
//     resident is unloaded on success, failure, and cancellation, and the
//     eviction hook runs before the load;
//   * token budget caps, the prompt posture, the thinking-block strip, and the
//     on-disk install check.
//
// What is NOT covered here, and cannot be: loading the real
// `mlx-community/Qwen3-1.7B-4bit` weights, Metal decoding, and the latency and
// peak-memory numbers that go with them. That is a device check.

@main
struct CheckQwen {
    static func main() async throws {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        // MARK: - Arbiter: a fresh instance starts idle

        let fresh = ModelMemoryArbiter()
        let freshSnapshot = await fresh.snapshot()
        let freshTranscriptionMayStart = await fresh.transcriptionMayStart
        let freshAskMayLoad = await fresh.askMayLoad
        expect(freshSnapshot.lease == .none, "a fresh arbiter holds no lease")
        expect(freshTranscriptionMayStart && freshAskMayLoad, "a fresh arbiter allows both sides to start")

        // MARK: - Arbiter: two concurrent asks serialize

        let serialArbiter = ModelMemoryArbiter()
        let serialResident = FakeResident()
        async let firstAsk: Int = serialArbiter.withQwenAsk(serialResident) {
            try await Task.sleep(nanoseconds: 40_000_000)
            return 1
        }
        async let secondAsk: Int = serialArbiter.withQwenAsk(serialResident) {
            try await Task.sleep(nanoseconds: 40_000_000)
            return 2
        }
        let (firstValue, secondValue) = try await (firstAsk, secondAsk)
        let serialTotals = await serialResident.totals()
        let afterSerial = await serialArbiter.snapshot()

        expect(Set([firstValue, secondValue]) == [1, 2], "both concurrent asks return their own result")
        expect(serialTotals.maxConcurrent == 1, "two concurrent ask leases never overlap")
        expect(serialTotals.loads == 2 && serialTotals.unloads == 2, "each ask loads and unloads once")
        expect(afterSerial.lease == .none && !afterSerial.qwenResident, "the slot is free after both asks")

        // MARK: - Arbiter: a held transcription lease makes an ask wait

        let transcriptFirstArbiter = ModelMemoryArbiter()
        let transcriptFirstResident = FakeResident()
        await transcriptFirstArbiter.acquireTranscriptionLease()
        let waitingAsk = Task {
            try await transcriptFirstArbiter.withQwenAsk(transcriptFirstResident) { 7 }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        let blockedSnapshot = await transcriptFirstArbiter.snapshot()
        let blockedTotals = await transcriptFirstResident.totals()

        expect(!blockedSnapshot.askLeaseHeld, "an ask waits while a transcription lease is held")
        expect(blockedTotals.loads == 0, "the ask model is not loaded while transcription holds the lease")

        await transcriptFirstArbiter.releaseTranscriptionLease()
        let waitingValue = try await waitingAsk.value
        let resumedTotals = await transcriptFirstResident.totals()

        expect(waitingValue == 7, "the waiting ask runs once the transcription lease is released")
        expect(resumedTotals.loads == 1 && resumedTotals.unloads == 1, "the waiting ask loaded and unloaded once")

        let queuedCancelArbiter = ModelMemoryArbiter()
        let queuedCancelResident = FakeResident()
        await queuedCancelArbiter.acquireTranscriptionLease()
        let queuedCancel = Task {
            do {
                _ = try await queuedCancelArbiter.withQwenAsk(queuedCancelResident) { 1 }
                return false
            } catch is CancellationError {
                return await queuedCancelArbiter.currentLease == .transcription(count: 1)
            }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        // Release eventually so the pre-fix implementation fails instead of hanging.
        let unblock = Task {
            do {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                await queuedCancelArbiter.releaseTranscriptionLease()
            } catch is CancellationError {}
        }
        queuedCancel.cancel()
        let cancelledWhileBlocked = try await queuedCancel.value
        unblock.cancel()
        await queuedCancelArbiter.releaseTranscriptionLease()
        let queuedCancelTotals = await queuedCancelResident.totals()
        expect(cancelledWhileBlocked, "a queued ask cancels without waiting for transcription to release")
        expect(queuedCancelTotals.loads == 0 && queuedCancelTotals.unloads == 0,
               "cancelling before acquisition never loads or unloads the model")

        // MARK: - Arbiter: a held ask lease makes transcription wait

        let askFirstArbiter = ModelMemoryArbiter()
        let askFirstResident = FakeResident()
        let transcriptionStarted = Flag()
        let askBodyRan = Flag()

        let askTask = Task {
            try await askFirstArbiter.withQwenAsk(askFirstResident) {
                await askBodyRan.set()
                // Give the transcription task a chance to (incorrectly) start.
                try await Task.sleep(nanoseconds: 80_000_000)
                return "answer"
            }
        }
        // Wait until the ask lease is definitely held before racing it.
        var spins = 0
        var bodyRan = await askBodyRan.isSet
        while !bodyRan, spins < 200 {
            try await Task.sleep(nanoseconds: 1_000_000)
            bodyRan = await askBodyRan.isSet
            spins += 1
        }
        expect(bodyRan, "the ask body runs while the lease is held")

        let transcriptionTask = Task {
            await askFirstArbiter.acquireTranscriptionLease()
            await transcriptionStarted.set()
            await askFirstArbiter.releaseTranscriptionLease()
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        let transcriptionStartedWhileAsking = await transcriptionStarted.isSet
        expect(!transcriptionStartedWhileAsking, "transcription waits while Qwen3 is resident")

        let answer = try await askTask.value
        await transcriptionTask.value
        let transcriptionStartedAfter = await transcriptionStarted.isSet
        expect(answer == "answer", "the ask returns its value")
        expect(transcriptionStartedAfter, "transcription proceeds after Qwen3 unloads")
        let askFirstSnapshot = await askFirstArbiter.snapshot()
        expect(askFirstSnapshot.lease == .none, "the ask lease is released after the ask")

        // MARK: - Arbiter: unload on failure, and the lease is still released

        let failingArbiter = ModelMemoryArbiter()
        let failingResident = FakeResident()
        await failingResident.setFailOnLoad(true)
        var threw = false
        do {
            _ = try await failingArbiter.withQwenAsk(failingResident) { 1 }
        } catch {
            threw = true
        }
        let failingTotals = await failingResident.totals()
        let failingSnapshot = await failingArbiter.snapshot()

        expect(threw, "a failing load surfaces as an error")
        expect(failingTotals.unloads >= 1, "a failed load still unloads")
        expect(failingSnapshot.lease == .none && !failingSnapshot.qwenResident,
               "a failed load still releases the slot")

        let bodyThrowsArbiter = ModelMemoryArbiter()
        let bodyThrowsResident = FakeResident()
        struct BodyFailed: Error {}
        var bodyThrew = false
        do {
            _ = try await bodyThrowsArbiter.withQwenAsk(bodyThrowsResident) { () async throws -> Int in
                throw BodyFailed()
            }
        } catch {
            bodyThrew = true
        }
        let bodyThrowTotals = await bodyThrowsResident.totals()
        let bodyThrowsSnapshot = await bodyThrowsArbiter.snapshot()
        expect(bodyThrew, "a throwing body surfaces its error")
        expect(bodyThrowTotals.unloads == 1, "a throwing body still unloads exactly once")
        expect(bodyThrowsSnapshot.lease == .none, "a throwing body releases the slot")

        // MARK: - Arbiter: cancellation unloads

        let cancelArbiter = ModelMemoryArbiter()
        let cancelResident = FakeResident()
        let cancelTask = Task {
            try await cancelArbiter.withQwenAsk(cancelResident) {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return 0
            }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        cancelTask.cancel()
        var cancelled = false
        do {
            _ = try await cancelTask.value
        } catch {
            cancelled = true
        }
        let cancelTotals = await cancelResident.totals()
        let cancelSnapshot = await cancelArbiter.snapshot()
        expect(cancelled, "a cancelled ask reports cancellation")
        expect(cancelTotals.unloads == 1, "a cancelled ask unloads once")
        expect(cancelSnapshot.lease == .none, "a cancelled ask releases the slot")

        // MARK: - Arbiter: the eviction hook runs before the load

        let evictionArbiter = ModelMemoryArbiter()
        let evictionResident = FakeResident()
        await evictionArbiter.registerTranscriptionEviction {
            await evictionResident.record("evict")
        }
        _ = try await evictionArbiter.withQwenAsk(evictionResident) { true }
        let evictionEvents = await evictionResident.events()
        expect(evictionEvents == ["evict", "load", "unload"], "eviction runs before the Qwen3 load")

        // MARK: - Arbiter: unbalanced releases never go negative

        let balanceArbiter = ModelMemoryArbiter()
        await balanceArbiter.releaseTranscriptionLease()
        await balanceArbiter.releaseAskLease()
        let balanceSnapshot = await balanceArbiter.snapshot()
        expect(balanceSnapshot.transcriptionLeases == 0, "a stray transcription release is ignored")
        expect(!balanceSnapshot.askLeaseHeld, "a stray ask release is ignored")

        // MARK: - Token budget

        expect(QwenAskLimits.maxAnswerTokens == 512, "the answer cap is 512 tokens")
        expect(QwenAskLimits.answerTokenBudget(promptTokens: 0) == 512, "an empty prompt gets the full cap")
        expect(QwenAskLimits.answerTokenBudget(promptTokens: 40_900) == 60, "the budget shrinks with a long prompt")
        expect(QwenAskLimits.answerTokenBudget(promptTokens: 40_960) == 0, "a full context has no answer room")
        expect(QwenAskLimits.answerTokenBudget(promptTokens: 50_000) == 0, "an over-long prompt is refused")
        expect(QwenAskLimits.answerTokenBudget(promptTokens: -5) == 512, "a negative count is clamped")

        // MARK: - Prompt posture

        expect(!QwenAskPrompt.systemInstructions.isEmpty, "a system instruction exists")
        expect(QwenAskPrompt.systemInstructions.contains("evidence"), "the system instruction is evidence-first")
        expect(
            QwenAskPrompt.systemInstructions.contains("reasoning"),
            "the system instruction tells the model not to show its reasoning"
        )

        // MARK: - Thinking-block strip

        expect(
            QwenAskAnswer.withoutReasoning(
                "<think>\nweighing options\n</think>\n\nANSWER: five.\nCITATIONS: 1"
            ) == "ANSWER: five.\nCITATIONS: 1",
            "a closed thinking block is removed before the parser sees it"
        )
        expect(
            QwenAskAnswer.withoutReasoning("ANSWER: five.\nCITATIONS: 1")
                == "ANSWER: five.\nCITATIONS: 1",
            "an answer without a thinking block is untouched"
        )
        expect(
            QwenAskAnswer.withoutReasoning("<think>\nstill thinking").isEmpty,
            "a response truncated mid-thought yields no answer"
        )
        expect(
            QwenAskAnswer.withoutReasoning("  ANSWER: five.  ") == "ANSWER: five.",
            "surrounding whitespace is trimmed"
        )

        // MARK: - Defaults on a cold path

        expect(
            QwenAskWeights.small.approximateDownloadBytes > 900_000_000,
            "the pinned model is a roughly 1 GB download"
        )
        expect(
            !QwenAskWeights.small.isInstalled(in: URL(fileURLWithPath: "/nonexistent-hootz-qwen")),
            "a missing directory is not an install"
        )
        expect(
            QwenAskWeights.small.modelDirectory.path.hasSuffix("snapshots/" + QwenAskWeights.small.revision),
            "the weights location is the HubCache snapshot for the pinned commit"
        )
        expect(
            !QwenAskWeights.requiredFiles.isEmpty,
            "the install check knows which files the loader needs"
        )
        let fakeSnapshot = FileManager.default.temporaryDirectory
            .appending(path: "hootz-weight-check-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: fakeSnapshot, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fakeSnapshot) }
        for file in QwenAskWeights.requiredFiles {
            try Data("truncated".utf8).write(to: fakeSnapshot.appending(path: file))
        }
        expect(
            !QwenAskWeights.small.isInstalled(in: fakeSnapshot)
                && !QwenAskWeights.large.isInstalled(in: fakeSnapshot),
            "a truncated snapshot with every required filename is not an install"
        )

        // MARK: - Report

        for failure in failures { print("FAIL — \(failure)") }
        print("Qwen checks: \(checks - failures.count)/\(checks) passed.")
        if !failures.isEmpty { exit(1) }
    }
}

// MARK: - Test doubles

/// Records what the arbiter asked the model to do, including how many asks
/// overlapped, so "two leases serialize" is measured rather than assumed.
actor FakeResident: QwenAskResidentModel {
    private var loads = 0
    private var unloads = 0
    private var active = 0
    private var maxConcurrent = 0
    private var recordedEvents: [String] = []
    private var failsOnLoad = false

    struct Totals: Sendable {
        let loads: Int
        let unloads: Int
        let active: Int
        let maxConcurrent: Int
    }

    func setFailOnLoad(_ value: Bool) { failsOnLoad = value }

    func loadIfNeeded() async throws {
        if failsOnLoad {
            recordedEvents.append("load-failed")
            throw QwenAskError.modelNotLoaded
        }
        loads += 1
        recordedEvents.append("load")
        active += 1
        maxConcurrent = max(maxConcurrent, active)
    }

    func unload() async {
        if active > 0 { active -= 1 }
        unloads += 1
        recordedEvents.append("unload")
    }

    func record(_ event: String) { recordedEvents.append(event) }
    func events() -> [String] { recordedEvents }
    func totals() -> Totals {
        Totals(loads: loads, unloads: unloads, active: active, maxConcurrent: maxConcurrent)
    }
}

/// A one-way flag for cross-task assertions.
actor Flag {
    private var value = false
    func set() { value = true }
    var isSet: Bool { value }
}
