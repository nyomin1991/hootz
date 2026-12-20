import Foundation

// The downstream job loop: "transcript committed" becomes "resumable evidence
// published", one bounded range at a time, without ever holding a database
// transaction open across a model call.
//
// Three files split the work. `DownstreamLedger` owns durability (SQLite rows,
// claim tokens, lease expiry, coverage counters). `DownstreamInference` owns
// range planning, rendering, schemas and the one model call. This file owns
// scheduling only: which job runs, on which engine, with what admission, and
// what happens when the model says no. It stores no job state of its own —
// queued/running/blocked/done/empty/superseded/review all live in the ledger,
// so a relaunch resumes from the store rather than from memory.
//
// Why a lease instead of a transaction
// ------------------------------------
// A single scan can take seconds. Holding SQLite open across it would block
// every reader (search, transcript, UI) and would be killed with the process
// mid-write. So the loop runs in three short transactions with a long gap:
//
//   1. claim    — pick one eligible job, mint a random lease token, stamp an
//                 expiry tick. Nothing else is claimed while that token lives.
//   2. read     — snapshot the exact generation and segment list for the job.
//   3. scan     — NO transaction open. One `scanLocate` call, cancellable.
//   4. validate — pure, in memory, against the exact lines that were rendered.
//   5. publish  — short write session that re-checks the token, the expiry and
//                 the generation atomically, then writes observations plus the
//                 completion checkpoint (done/empty/superseded/review).
//
// `actor` reentrancy is the sharp edge here. Every `await` is a suspension
// point where another caller (a new commit, a user action, a capture start)
// can run to completion. So: the lease is taken once, before the first `await`
// of the job, and re-verified after every `await` that could have let a
// competing writer in. A late or cancelled callback therefore fails the token
// check and can never publish. A lease that is abandoned (crash, cancellation,
// process suspension) is not a leak: it expires and
// `reclaimDeadLeases(now:)` puts the row back in the queue.
//
// Backend routing
// ---------------
// The user's Settings choice is authoritative, exactly as it is for summaries:
// `.apple` when `SpeechEngineSettings.shared.prefersAppleIntelligence` is true
// (the default), `.qwen` when they chose Qwen3. It is resolved once per run so
// one run never splits across engines, and it is recorded in the metric and (by
// the ledger) on the job row. An engine that cannot run is reported as
// blocked — never silently swapped for the other one, because the founder's
// choice between the two is the comparison.
//
// Failure → action
// ----------------
// The mapping is deliberately coarse and total; every `DownstreamIssue` has
// exactly one reaction (see `reaction(for:attempt:jitter:)`):
//
//   rateLimited                      → jittered backoff 30s / 2min / 10min
//   storeUnavailable                 → short backoff (5s), the row is intact
//   unavailable / assetsUnavailable  → block this engine (10 min) and retry on
//   / unsupportedLanguage              capability change; the job is parked, not lost
//   guardrail / refusal              → mark review; the permitted source is kept
//                                      for the user. Never auto-retried to bypass
//                                      a safety verdict.
//   badReference                     → review; the reply could not be grounded
//   contextExceeded / truncatedOutput→ supersede with smaller children, bounded
//                                      to depth 3, else review
//   cancelled                        → nothing is published; the lease expires
//   unknown                          → backoff ladder, review on the 3rd attempt
//
// Review and split are persisted through `markReview` / `supersede`; backoff
// and block parking persist through `postpone` / `block`, so a relaunch resumes
// them from the store, not from memory.
//
// Admission
// ---------
// One heavy worker at a time, modelled on `ModelMemoryArbiter`: a single slot,
// a continuation queue, and priorities so live capture and explicit user
// actions always beat an automatic scan. Capture additionally *preempts*: it
// cancels the in-flight scan rather than waiting for it, because a recording
// must not queue behind a background knowledge sweep. Thermal/memory pressure
// is expressed as `Environment.shouldThrottle`, which drops the optional
// `.highlight` stage and shortens the per-run budget.
//
// Metrics are text-free by construction: `DownstreamRunMetric` carries only a
// job id, an engine, timings, token counts, a fixed error class token, a
// thermal state token and a timestamp. No prompt, transcript line, name or
// quote can reach it — the error class is mapped from a closed enum, never
// from `String(describing:)`.
//
// ASSUMPTIONS about the two sibling files, re-checked against the versions of
// `DownstreamInference.swift` and `DownstreamLedger.swift` that are on disk:
//
//   * Ledger surface actually used:
//       `claim(now:stage:) -> DownstreamLease?` (non-throwing),
//       `segments(sourceID:generation:) throws -> [DownstreamSegmentRef]`,
//       `stillOwns(_:now:) -> Bool`,
//       `publish(_:observations:now:) throws -> Bool`,
//       `supersede(_:children:now:) throws`,
//       `markReview(_:now:) throws`,
//       `coverage(sourceID:) -> DownstreamCoverage` (`done` and `total` only),
//       `reclaimDeadLeases(now:)`.
//   * Persistent-failure surface used:
//       `postpone(_:now:untilEligibleAt:)` (jittered retry parking),
//       `block(_:now:untilEligibleAt:)` / `unblockBlocked()` (capability
//       failure parking), and `writeMetric(_:)` (run_metric). `deferLease`
//       routes both parking flavors into the ledger so a relaunch resumes
//       blocking/backoff from the store, not from memory. `review` is durable
//       through `markReview`; splits are durable through `supersede`.
//   * `DownstreamInference` (as on disk): planning and rendering live on
//     `DownstreamPlanner` (`referenceWindow(around:in:)`, `window(core:in:)`,
//     `fits(_:tokenBudget:)`); `DownstreamInference` owns `tokenBudget`,
//     `scanLocate`, `validate` (returns `.valid`, `.saturated`, `.outsideCore`,
//     `.badPrior`, `.invalidEvidence`) and `issue(from:)`, which this file
//     delegates its error mapping to.
//   * Rendering needs transcript text (`DownstreamLine(ref:text:)`), while the
//     ledger returns refs only. The coordinator takes a `segmentText` provider
//     at init keyed by (source id, ref); it must return the exact text of the
//     revision the ref names and throw if that revision is gone.
//   * Ticks (`now:`) are epoch SECONDS, because `claim` expires a lease 30
//     ticks after it was taken (`until = now + 30`). Backoff ladders and
//     capability rechecks are in the same unit. `elapsedMilliseconds` on the
//     metric is the only millisecond value.
//   * `DownstreamObservation.runID` is the job id that produced the
//     observation; `trackKey` has no resolver in this build, so the coordinator
//     issues a provisional, content-free key (see `trackKey(...)`).
//   * `DownstreamRangeJob.backend` is stamped per attempt via
//     `ledger.recordBackend(_:jobID:)` at the top of `runOneJob`, so the
//     diagnostics screen can show which engine each range used even when the
//     attempt failed; it is also recorded on the metric.
//   * `DownstreamCoverage` now carries `queued`/`running`/`blocked`/`review`
//     besides `done`/`total`; `backlog` reads the per-state counts directly.

// MARK: - Backlog summary

/// What is outstanding for one source, for the UI layer. Counts only; never
/// transcript text, never a job payload.
///
/// Superseded parents are not counted anywhere: the ledger's `total` already
/// excludes superseded ranges, and `pending` is `total - done`, so a superseded
/// parent is never added alongside the children that replaced it. `blocked`
/// and `review` come from the ledger's per-state coverage counts.
struct DownstreamBacklogSummary: Equatable, Sendable {
    var pending: Int
    var blocked: Int
    var review: Int

    static let clear = DownstreamBacklogSummary(pending: 0, blocked: 0, review: 0)

    /// Nothing left to do automatically.
    var isEmpty: Bool { pending == 0 && blocked == 0 && review == 0 }

    /// Something the user has to look at, or something the app cannot finish
    /// on its own.
    var needsAttention: Bool { blocked > 0 || review > 0 }
}

// MARK: - Coordinator

/// Drives the downstream worker: admission, backend choice, one scan per
/// iteration, and the reaction to whatever the model did.
///
/// Stateless about job state on purpose. Everything that must survive a
/// relaunch is in the ledger; the coordinator only remembers two things: which
/// engine it just found blocked (so it stops spending doomed requests) and the
/// last handful of metrics for the diagnostics screen.
actor DownstreamCoordinator {

    // MARK: Admission vocabulary

    /// Who is asking for the single heavy slot. Higher wins, always.
    enum Priority: Int, Comparable, Sendable {
        /// Automatic background scan: the only preemptible user of the slot.
        case scan = 0
        /// An explicit user action ("find commitments now", retry, review
        /// confirmation). Waits for a running scan, beats queued scans.
        case user = 1
        /// Live capture / transcription. Preempts a running scan.
        case capture = 2

        static func < (lhs: Priority, rhs: Priority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    /// The pressure signals the loop is allowed to see. Kept as plain values so
    /// this file needs no UIKit and no `ProcessInfo` polling of its own.
    struct Environment: Equatable, Sendable {
        /// True under thermal pressure, low power mode or a memory warning.
        /// Optional work (`.highlight`) is skipped and the per-run budget is
        /// cut; `.locate` still runs, because it is what the feature promises.
        var shouldThrottle: Bool = false
        /// A short, fixed token ("nominal", "fair", "serious", "critical"),
        /// recorded in metrics. Never free-form text.
        var thermalState: String? = nil
        /// False while the app is being suspended or torn down. The loop stops
        /// at the next iteration boundary.
        var isProcessActive: Bool = true

        static let normal = Environment()
    }

    /// One reaction per issue class. Total by construction: no issue can fall
    /// through to "retry forever". Not private: `reaction(for:attempt:jitter:)`
    /// is internal so a host-side check can exercise the table without a model.
    enum Reaction: Equatable {
        /// Publish nothing and let the lease expire. Cancellation only.
        case none
        /// Needs the user; the permitted source is kept.
        case review
        /// The engine itself cannot answer right now. Park and wait for a
        /// capability change.
        case block
        /// Persisted, jittered retry at `retryAfter`.
        case backoff(Int64)
        /// Split the range into disjoint children, bounded by depth.
        case split
    }

    private struct Waiter {
        let id: UUID
        let priority: Priority
        let continuation: CheckedContinuation<Void, Never>
    }

    // MARK: Tuning

    /// A split chain stops here: 100 lines → 50 → 25 → 13, then review. Three
    /// halvings is enough to get any realistic range inside a context window,
    /// and a fourth would turn a pathological row into a job storm.
    static let maximumSplitDepth = 3
    /// Jobs one automatic run may execute. Bounded so a foreground kick cannot
    /// turn into an unbounded background burn.
    static let maximumJobsPerRun = 8
    /// Jobs one throttled run may execute.
    static let throttledJobsPerRun = 2
    /// Jobs a commit-triggered drain may execute.
    static let backloggedJobsPerRun = 4
    /// The rate-limit ladder, before jitter, in ticks (seconds).
    static let rateLimitLadderTicks: [Int64] = [30, 120, 600]
    /// Retry delay when the store refused a write. Short: the row is intact.
    static let storeRetryTicks: Int64 = 5
    /// How long one engine-level blocker is trusted before a job is allowed to
    /// probe the engine again.
    static let capabilityRecheckTicks: Int64 = 10 * 60
    /// Upper bound of the random jitter added to every backoff, in ticks.
    static let maximumBackoffJitterTicks: Int64 = 5
    /// Metrics kept in memory for the diagnostics screen.
    static let metricRetention = 32

    // MARK: Dependencies

    private let ledger: DownstreamLedger
    /// Supplies the stored transcript text for one segment ref of one source, at
    /// exactly the revision the ref names. `DownstreamSegmentRef` deliberately
    /// carries no text, and the ledger surface returns refs only, so the
    /// coordinator takes this from the transcript projection. It may throw if
    /// that revision no longer exists — treated as a stale snapshot (review).
    private let segmentText: @Sendable (String, DownstreamSegmentRef) async throws -> String
    private let modelDependency: DownstreamModelDependency
    /// The context window of the engine this run uses, in tokens, as the engine
    /// itself reports it. 0 or less means "not reported": the pre-flight size
    /// check is skipped and the scan surfaces any context failure itself.
    private let contextTokens: Int
    /// The source segmentation width the ingest step used. The split-depth
    /// ceiling is derived against this width, never the whole source length.
    private let planningWidth: Int
    /// Text-free metric sink. Wire it to the ledger's metric table; the default
    /// drops metrics, which keeps host checks silent.
    private let onMetric: @Sendable (DownstreamRunMetric) -> Void
    /// Called whenever a source's evidence or coverage counters changed, so
    /// dependent projections (search index, timeline badges, the review list)
    /// can be marked dirty and re-read. Never carries content.
    private let onSourceChanged: @Sendable (String) -> Void
    /// Test hook for the backoff jitter: given the ceiling, return the jitter.
    private let jitter: @Sendable (Int64) -> Int64

    // MARK: Admission state

    private var slot: Priority?
    private var waiters: [Waiter] = []
    /// Set the moment capture asks for the slot. From then on no scan is
    /// granted, and the running scan is cancelled.
    private var captureRequested = false
    /// The in-flight scan, so capture can cancel it instead of waiting.
    private var runningScan: Task<DownstreamScanOutcome, Error>?

    // MARK: Loop state

    private var environment: Environment = .normal
    /// Engine-level blockers, in memory only: no requests are spent on a
    /// backend known to be unavailable until the tick passes or the engine's
    /// capability changes.
    private var blockedEngines: [DownstreamBackend: Int64] = [:]
    /// Rate-limit / store backoff per backend, in memory. The ledger has no
    /// failed-attempt writer; see the file header. The lease is abandoned
    /// and expires, then the job is claimable again once this tick passes.
    private var retryEngines: [DownstreamBackend: Int64] = [:]
    /// Rotates the first stage tried, so `.highlight` is not starved by a
    /// steady stream of `.locate` work (and vice versa).
    private var stageCursor = 0
    /// One drain at a time. A second trigger during a drain sets a flag so the
    /// running drain does one more pass with its remaining budget.
    private var isDraining = false
    private var drainRequested = false
    /// The source of the most recent commit trigger. Diagnostic only: `claim`
    /// has no source filter, so the ledger — not the coordinator — decides
    /// which eligible row runs next.
    private var mostRecentCommitSource: String?
    private var metrics: [DownstreamRunMetric] = []

    // MARK: - Init

    init(
        ledger: DownstreamLedger,
        segmentText: @escaping @Sendable (String, DownstreamSegmentRef) async throws -> String,
        modelDependency: DownstreamModelDependency = .live,
        contextTokens: Int = 4096,
        planningWidth: Int = 20,
        onMetric: @escaping @Sendable (DownstreamRunMetric) -> Void = { _ in },
        onSourceChanged: @escaping @Sendable (String) -> Void = { _ in },
        jitter: @escaping @Sendable (Int64) -> Int64 = { ceiling in
            ceiling <= 0 ? 0 : Int64.random(in: 0...ceiling)
        }
    ) {
        self.ledger = ledger
        self.segmentText = segmentText
        self.modelDependency = modelDependency
        self.contextTokens = contextTokens
        self.planningWidth = planningWidth
        self.onMetric = onMetric
        self.onSourceChanged = onSourceChanged
        self.jitter = jitter
    }

    // MARK: - Admission (one heavy worker at a time)

    /// Takes the slot at scan priority. Returns false when the caller was
    /// cancelled while waiting, in which case `release()` must NOT be called.
    ///
    /// Modelled on `ModelMemoryArbiter`: waiters park on a continuation, are
    /// woken in priority order, re-check the predicate, and go back to sleep if
    /// a peer won. Imbalance is impossible — every successful acquire has
    /// exactly one release.
    @discardableResult
    func acquire() async -> Bool {
        do {
            try await acquireOrAbort(.scan)
            return true
        } catch {
            return false
        }
    }

    /// Takes the slot at an explicit priority. Same contract as `acquire()`.
    @discardableResult
    func acquire(_ priority: Priority) async -> Bool {
        do {
            try await acquireOrAbort(priority)
            return true
        } catch {
            return false
        }
    }

    /// Releases the slot and wakes the highest-priority waiter. A no-op when
    /// nothing is held, so a stray call can never free somebody else's slot.
    func release() {
        guard slot != nil else { return }
        slot = nil
        wakeWaiters()
    }

    /// Live capture / transcription is about to start. Cancels the running
    /// scan (a recording never queues behind a knowledge sweep) and waits for
    /// the slot. Pair with `endCapture()`.
    func beginCapture() async {
        try? await acquireOrAbort(.capture)
    }

    func endCapture() {
        // Only release a slot this call actually holds; a capture that was
        // cancelled on the way in must not free a scan's slot.
        guard slot == .capture else { return }
        release()
    }

    /// Cancels the in-flight scan without taking the slot. The scan's result is
    /// discarded — a cancelled callback fails the token check and never
    /// publishes — and the lease is left to expire.
    func cancelRunningScan() {
        runningScan?.cancel()
    }

    /// What currently holds the slot, for diagnostics and tests.
    func currentPriority() -> Priority? { slot }

    /// Number of callers parked waiting for the slot.
    func waitingCount() -> Int { waiters.count }

    private func acquireOrAbort(_ priority: Priority) async throws {
        let id = UUID()
        do {
            try await withTaskCancellationHandler {
                if priority == .capture {
                    captureRequested = true
                    runningScan?.cancel()
                }
                while slot != nil || (priority != .capture && captureRequested) {
                    try Task.checkCancellation()
                    await withCheckedContinuation { continuation in
                        waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
                    }
                }
                try Task.checkCancellation()
                slot = priority
                if priority == .capture { captureRequested = false }
            } onCancel: {
                Task { await self.cancelWait(id) }
            }
        } catch {
            // A cancelled capture must not leave the gate latched shut for
            // every scan that follows.
            if priority == .capture {
                captureRequested = false
                wakeWaiters()
            }
            throw error
        }
    }

    private func cancelWait(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume()
        wakeWaiters()
    }

    /// Wakes every waiter at the highest priority. Capture only wakes capture
    /// waiters, so a queued scan cannot spin while a recording is starting.
    private func wakeWaiters() {
        guard slot == nil, !waiters.isEmpty else { return }
        let eligible = captureRequested ? waiters.filter { $0.priority == .capture } : waiters
        guard let best = eligible.map(\.priority).max() else { return }
        var remaining: [Waiter] = []
        var resuming: [CheckedContinuation<Void, Never>] = []
        for waiter in waiters {
            if waiter.priority == best {
                resuming.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        for continuation in resuming { continuation.resume() }
    }

    // MARK: - Environment

    func updateEnvironment(_ environment: Environment) {
        self.environment = environment
    }

    func setShouldThrottle(_ shouldThrottle: Bool) {
        environment.shouldThrottle = shouldThrottle
    }

    func currentEnvironment() -> Environment { environment }

    // MARK: - Lifecycle

    /// Foreground start: reclaim anything a killed or suspended process left
    /// claimed, and forget engine blockers that were only a guess from the last
    /// session.
    func foregroundDidBecomeActive() async {
        blockedEngines.removeAll()
        await ledger.reclaimDeadLeases(now: Self.tick())
    }

    /// The engine became available, or the user changed the Settings choice.
    /// Clears the in-memory blocker and releases every durable `blocked` job so
    /// the next run probes the engine again.
    func capabilityDidChange() async {
        blockedEngines.removeAll()
        await ledger.unblockBlocked()
    }

    // MARK: - Observation for the UI

    /// The ledger's coverage counters for one source, passed through untouched.
    func coverage(of sourceID: String) async -> DownstreamCoverage {
        await ledger.coverage(sourceID: sourceID)
    }

    /// Pending / blocked / review counts for one source, without counting a
    /// superseded parent alongside the children that replaced it.
    func pendingBacklog(for sourceID: String) async -> DownstreamBacklogSummary {
        let coverage = await ledger.coverage(sourceID: sourceID)
        return Self.backlog(from: coverage)
    }

    /// The only place `DownstreamCoverage` fields are read: weighted `done` /
    /// `total` (superseded parents excluded) plus the per-state counts, so
    /// unfinished work is `total - done` and blocked/review are exact.
    static func backlog(from coverage: DownstreamCoverage) -> DownstreamBacklogSummary {
        DownstreamBacklogSummary(
            pending: max(0, coverage.total - coverage.done),
            blocked: coverage.blocked,
            review: coverage.review
        )
    }

    /// The last few metrics, newest last. Text-free by construction.
    func recentMetrics() -> [DownstreamRunMetric] { metrics }

    /// The source id of the most recent commit trigger, for diagnostics.
    func lastCommitSource() -> String? { mostRecentCommitSource }

    // MARK: - Job loop

    /// Runs the worker until there is nothing eligible left, the per-run budget
    /// is spent, the process is going away, or the caller cancels.
    ///
    /// `locator` is the caller's hint only: the user's Settings choice is
    /// authoritative and is resolved once, before the first claim, so a single
    /// run never mixes engines.
    func run(locator: DownstreamBackend) async {
        let backend = await Self.authoritativeBackend(hint: locator)
        await drain(backend: backend, limit: Self.maximumJobsPerRun)
    }

    /// A transcript was committed (or the user asked for a scan): drain now
    /// with a small budget. A commit is the cheapest possible trigger — it
    /// costs one claim and, usually, one scan.
    func runBacklogged(from sourceID: String) async {
        mostRecentCommitSource = sourceID
        blockedEngines.removeAll()
        let backend = await Self.authoritativeBackend(hint: .apple)
        await drain(backend: backend, limit: Self.backloggedJobsPerRun)
    }

    /// One drain at a time. A trigger that arrives mid-drain does not start a
    /// second loop (which would only queue behind admission); it asks the
    /// running loop for one more pass with whatever budget is left.
    private func drain(backend: DownstreamBackend, limit: Int) async {
        guard !isDraining else {
            drainRequested = true
            return
        }
        isDraining = true
        defer { isDraining = false }
        var budget = limit
        while budget > 0 {
            drainRequested = false
            budget = await drainPass(backend: backend, budget: budget)
            if !drainRequested { break }
        }
    }

    /// Returns the unused budget, so a re-triggered drain continues rather than
    /// restarting.
    private func drainPass(backend: DownstreamBackend, budget: Int) async -> Int {
        var remaining = budget
        var executed = 0
        let cap = environment.shouldThrottle ? min(budget, Self.throttledJobsPerRun) : budget

        while remaining > 0, executed < cap, !Task.isCancelled {
            let snapshot = environment
            // Suspension/teardown: stop at the boundary, never mid-write.
            guard snapshot.isProcessActive else { break }
            // An engine that just said it cannot answer, or is backing off a
            // rate limit, stops the whole pass. Spending another request on it
            // would only burn a lease.
            let now = Self.tick()
            if let blockedUntil = blockedEngines[backend], blockedUntil > now { break }
            if let retryAt = retryEngines[backend], retryAt > now { break }

            // Optional work is the knowledge sweep; the locate pass is what the
            // feature promises, so throttling drops `.highlight` only.
            // Locate is the promise; the highlight sweep is optional and is the
            // first thing throttled away under memory/thermal pressure.
            let stages: [DownstreamJobStage] = snapshot.shouldThrottle
                ? [.locate]
                : [.locate, .highlight]
            var ranOne = false

            for offset in 0..<stages.count {
                let stage = stages[(stageCursor + offset) % stages.count]
                guard await acquireForScan() else { return 0 }
                guard let claimed = await ledger.claim(now: Self.tick(), stage: stage) else {
                    // Nothing eligible for this stage: hand the slot back and
                    // try the other stage before giving up.
                    release()
                    continue
                }
                stageCursor = (stageCursor + offset + 1) % stages.count
                await runOneJob(claimed, backend: backend)
                release()
                remaining -= 1
                executed += 1
                ranOne = true
                break
            }

            if !ranOne { break }
        }
        return remaining
    }

    private func acquireForScan() async -> Bool {
        do {
            try await acquireOrAbort(.scan)
            return true
        } catch {
            return false
        }
    }

    /// The whole life of one claimed job. Everything that must not survive a
    /// lost lease is computed locally and thrown away if the token check fails.
    private func runOneJob(_ lease: DownstreamLease, backend: DownstreamBackend) async {
        if lease.stage == .highlight {
            await runHighlightJob(lease, backend: backend)
            return
        }
        let clock = ContinuousClock()
        let started = clock.now
        // Record which engine runs this range even before the outcome, so a
        // failed attempt is still attributable on the diagnostics screen.
        try? await ledger.recordBackend(backend, jobID: lease.jobID)

        // 1. Read the exact snapshot for this lease's generation. Short,
        //    read-only, and closed before any inference.
        let segments: [DownstreamSegmentRef]
        do {
            segments = try await ledger.segments(
                sourceID: lease.source.sourceID,
                generation: lease.source.generation
            )
        } catch {
            // Anything the ledger throws here is a store problem, not a model
            // one: the range is still ours and will be retried after a short
            // backoff.
            await react(
                to: Self.storeIssue(from: error),
                lease: lease,
                segments: [],
                backend: backend,
                started: started
            )
            return
        }

        // 2. Re-verify ownership after the await. The lease token is the only
        //    write authority this task has; it is re-checked after every
        //    suspension point.
        guard await ledger.stillOwns(lease, now: Self.tick()) else {
            finish(lease, backend: backend, started: started, errorClass: "leaseLost")
            return
        }
        guard !Task.isCancelled else {
            // A cancelled task publishes nothing. The lease expires and the
            // ledger requeues the range with attempt + 1.
            finish(lease, backend: backend, started: started, errorClass: "cancelled")
            return
        }

        // 3. The claimed core must still address real segments of this exact
        //    generation. A mismatch is never a model failure: review it rather
        //    than guess at which lines the model was shown.
        guard lease.core.generation == lease.source.generation,
              lease.core.lo >= 0,
              lease.core.hi >= lease.core.lo,
              lease.core.hi < segments.count else {
            try? await ledger.markReview(lease, now: Self.tick())
            onSourceChanged(lease.source.sourceID)
            finish(lease, backend: backend, started: started, errorClass: "badReference")
            return
        }

        // 4. Plan and render the window. A ref carries provenance only, so the
        //    coordinator asks the transcript store for the exact text of every
        //    core and reference row it is about to render. A missing revision
        //    means the snapshot is stale — that is a review, never a scan of
        //    different text. Pure: nothing is written, nothing is claimed twice.
        let coreRefs = segments[lease.core.lo...lease.core.hi]
        let referenceRefs = DownstreamPlanner.referenceWindow(around: lease.core, in: segments)
        var lines: [DownstreamLine] = []
        lines.reserveCapacity(coreRefs.count + referenceRefs.count)
        do {
            for ref in coreRefs {
                lines.append(DownstreamLine(ref: ref, text: try await segmentText(lease.source.sourceID, ref)))
            }
            for ref in referenceRefs {
                lines.append(DownstreamLine(ref: ref, text: try await segmentText(lease.source.sourceID, ref)))
            }
        } catch {
            await react(
                to: Self.textIssue(from: error),
                lease: lease,
                segments: segments,
                backend: backend,
                started: started
            )
            return
        }

        // Reading text can suspend like any other await: re-verify ownership
        // before anything is built from this snapshot.
        guard await ledger.stillOwns(lease, now: Self.tick()) else {
            finish(lease, backend: backend, started: started, errorClass: "leaseLost")
            return
        }
        guard !Task.isCancelled else {
            finish(lease, backend: backend, started: started, errorClass: "cancelled")
            return
        }

        // Build the window from the reference refs already computed against the
        // FULL source list; `window(core:in:)` would re-derive them by array
        // position over the partial `lines` array and lose every REF row.
        let window = PlannedWindow(
            core: lease.core,
            reference: referenceRefs,
            renderedRows: DownstreamPlanner.render(
                core: lease.core, reference: referenceRefs, in: lines
            )
        )

        // 5. Refuse a prompt that cannot fit before spending a request. A
        //    reported context of 0 means the engine did not say: skip the
        //    pre-flight and let the scan surface a real context failure instead
        //    of splitting a range that may well fit.
        if contextTokens > 0 {
            let budget = DownstreamInference.tokenBudget(backend: backend, contextTokens: contextTokens)
            guard DownstreamPlanner.fits(window, tokenBudget: budget) else {
                await react(
                    to: .contextExceeded,
                    lease: lease,
                    segments: segments,
                    backend: backend,
                    started: started
                )
                return
            }
        }

        // 6. One inference scan, NO database transaction open. The scan runs in
        //    its own task so capture can cancel it without waiting for the
        //    model to finish.
        let dependency = modelDependency
        let scan = Task<DownstreamScanOutcome, Error> {
            try await DownstreamInference.scanLocate(
                window: window,
                backend: backend,
                modelDependency: dependency
            )
        }
        runningScan = scan
        let outcome: DownstreamScanOutcome
        do {
            outcome = try await withTaskCancellationHandler {
                try await scan.value
            } onCancel: {
                scan.cancel()
            }
        } catch {
            runningScan = nil
            await react(
                to: Self.issue(from: error),
                lease: lease,
                segments: segments,
                backend: backend,
                started: started
            )
            return
        }
        runningScan = nil

        // 7. A cancelled or late callback never publishes, even when the model
        //    answered: the task may have been cancelled while the reply was in
        //    flight, and the generation may have moved on.
        guard !Task.isCancelled else {
            finish(
                lease,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens,
                errorClass: "cancelled"
            )
            return
        }

        // 8. Validate the candidate against the exact window that was rendered.
        //    Validation is pure and knows nothing about storage. Saturation is
        //    checked first by the inference layer: six or more results means
        //    the range must be superseded, not published as full coverage.
        let validation = DownstreamInference.validate(
            outcome.picks,
            core: lease.core,
            reference: window.reference
        )
        switch validation {
        case .valid:
            break
        case .saturated:
            await react(
                to: .truncatedOutput,
                lease: lease,
                segments: segments,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens
            )
            return
        case .outsideCore, .badPrior, .invalidEvidence:
            // A pick outside the range, a prior that is not earlier, or a kind
            // outside the closed set: nothing here is publishable, and asking
            // again would only invite a guess. A human decides.
            await react(
                to: .badReference,
                lease: lease,
                segments: segments,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens
            )
            return
        }

        // 9. Every valid pick addresses a CORE row of this exact snapshot. An
        //    empty valid reply is coverage, not failure: the observations are
        //    empty and the ledger records `empty` for the range.
        let observations = outcome.picks.changes.compactMap {
            Self.observation(from: $0, lease: lease, segments: segments)
        }
        guard observations.count == outcome.picks.changes.count else {
            // A pick resolved outside the rendered window: not publishable.
            await react(
                to: .badReference,
                lease: lease,
                segments: segments,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens
            )
            return
        }

        await publish(
            lease,
            observations: observations,
            backend: outcome.backend,
            started: started,
            input: outcome.inputTokens,
            output: outcome.outputTokens
        )
    }

    /// The Pass 3 sweep for one `.highlight` lease: the same admission, snapshot
    /// and lease discipline as the locate path, but it scans for salient
    /// knowledge passages and publishes them through `publishHighlights`. The
    /// sweep is bounded by the 512-token reply ceiling and is the first work a
    /// coordinator throttles away under memory/thermal pressure; it is not hung
    /// off the locate `runningScan` handle, so capture preemption of an
    /// in-flight highlight call relies on cooperative cancellation plus the
    /// loop boundary instead of an immediate cancel.
    private func runHighlightJob(_ lease: DownstreamLease, backend: DownstreamBackend) async {
        let clock = ContinuousClock()
        let started = clock.now
        try? await ledger.recordBackend(backend, jobID: lease.jobID)

        let segments: [DownstreamSegmentRef]
        do {
            segments = try await ledger.segments(
                sourceID: lease.source.sourceID,
                generation: lease.source.generation
            )
        } catch {
            await react(
                to: Self.storeIssue(from: error),
                lease: lease,
                segments: [],
                backend: backend,
                started: started
            )
            return
        }
        guard await ledger.stillOwns(lease, now: Self.tick()) else {
            finish(lease, backend: backend, started: started, errorClass: "leaseLost")
            return
        }
        guard !Task.isCancelled else {
            finish(lease, backend: backend, started: started, errorClass: "cancelled")
            return
        }
        guard lease.core.generation == lease.source.generation,
              lease.core.lo >= 0,
              lease.core.hi >= lease.core.lo,
              lease.core.hi < segments.count else {
            try? await ledger.markReview(lease, now: Self.tick())
            onSourceChanged(lease.source.sourceID)
            finish(lease, backend: backend, started: started, errorClass: "badReference")
            return
        }

        let coreRefs = segments[lease.core.lo...lease.core.hi]
        let referenceRefs = DownstreamPlanner.referenceWindow(around: lease.core, in: segments)
        var lines: [DownstreamLine] = []
        lines.reserveCapacity(coreRefs.count + referenceRefs.count)
        do {
            for ref in coreRefs {
                lines.append(DownstreamLine(ref: ref, text: try await segmentText(lease.source.sourceID, ref)))
            }
            for ref in referenceRefs {
                lines.append(DownstreamLine(ref: ref, text: try await segmentText(lease.source.sourceID, ref)))
            }
        } catch {
            await react(
                to: Self.textIssue(from: error),
                lease: lease,
                segments: segments,
                backend: backend,
                started: started
            )
            return
        }
        guard await ledger.stillOwns(lease, now: Self.tick()) else {
            finish(lease, backend: backend, started: started, errorClass: "leaseLost")
            return
        }
        guard !Task.isCancelled else {
            finish(lease, backend: backend, started: started, errorClass: "cancelled")
            return
        }

        let window = PlannedWindow(
            core: lease.core,
            reference: referenceRefs,
            renderedRows: DownstreamPlanner.render(
                core: lease.core, reference: referenceRefs, in: lines
            )
        )

        let outcome: DownstreamHighlightOutcome
        do {
            outcome = try await DownstreamInference.scanHighlights(window: window, backend: backend)
            try Task.checkCancellation()
        } catch {
            await react(
                to: Self.issue(from: error),
                lease: lease,
                segments: segments,
                backend: backend,
                started: started
            )
            return
        }
        guard !Task.isCancelled else {
            finish(
                lease,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens,
                errorClass: "cancelled"
            )
            return
        }

        guard await ledger.stillOwns(lease, now: Self.tick()) else {
            finish(
                lease,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens,
                errorClass: "leaseLost"
            )
            return
        }
        do {
            let published = try await ledger.publishHighlights(
                lease, highlights: outcome.highlights.highlights, now: Self.tick()
            )
            if published {
                onSourceChanged(lease.source.sourceID)
                finish(
                    lease,
                    backend: outcome.backend,
                    started: started,
                    input: outcome.inputTokens,
                    output: outcome.outputTokens,
                    errorClass: nil
                )
            } else {
                finish(
                    lease,
                    backend: outcome.backend,
                    started: started,
                    input: outcome.inputTokens,
                    output: outcome.outputTokens,
                    errorClass: "leaseLost"
                )
            }
        } catch {
            let issue = Self.storeIssue(from: error)
            await deferLease(
                lease,
                backend: outcome.backend,
                issue: issue,
                retryAfter: Self.tick() + Self.storeRetryTicks,
                blocked: false
            )
            finish(
                lease,
                backend: outcome.backend,
                started: started,
                input: outcome.inputTokens,
                output: outcome.outputTokens,
                errorClass: Self.metricClass(issue)
            )
        }
    }

    /// The short write session. Re-checks the token immediately before the
    /// write, then relies on `publish`'s own atomic check (token + expiry +
    /// generation) as the authoritative one.
    private func publish(
        _ lease: DownstreamLease,
        observations: [DownstreamObservation],
        backend: DownstreamBackend,
        started: ContinuousClock.Instant,
        input: Int?,
        output: Int?
    ) async {
        guard await ledger.stillOwns(lease, now: Self.tick()) else {
            finish(
                lease,
                backend: backend,
                started: started,
                input: input,
                output: output,
                errorClass: "leaseLost"
            )
            return
        }

        do {
            let published = try await ledger.publish(
                lease,
                observations: observations,
                now: Self.tick()
            )
            if published {
                // Dependent projections (search index, timeline badge, review
                // list) are now stale for this source.
                onSourceChanged(lease.source.sourceID)
                finish(
                    lease,
                    backend: backend,
                    started: started,
                    input: input,
                    output: output,
                    errorClass: nil
                )
            } else {
                // Someone superseded the range or the generation moved on while
                // the scan was running. Nothing is written.
                finish(
                    lease,
                    backend: backend,
                    started: started,
                    input: input,
                    output: output,
                    errorClass: "leaseLost"
                )
            }
        } catch {
            let issue = Self.storeIssue(from: error)
            // The observations were never committed; hand the range back so it
            // is retried after a short backoff instead of expiring much later.
            await deferLease(
                lease,
                backend: backend,
                issue: issue,
                retryAfter: Self.tick() + Self.storeRetryTicks,
                blocked: false
            )
            finish(
                lease,
                backend: backend,
                started: started,
                input: input,
                output: output,
                errorClass: Self.metricClass(issue)
            )
        }
    }

    /// The ONE adapter for "this attempt failed; do not retry this backend
    /// before `retryAfter`". Persists the parking in the ledger (`block` for a
    /// capability failure, `postpone` for a jittered retry) so a relaunch
    /// resumes blocking/backoff from the store, and also updates the in-memory
    /// engine gate so the running drain stops spending requests this pass.
    /// A stale lease that no longer owns the job throws silently here and is
    /// left to expire, then `reclaimDeadLeases` requeues it.
    private func deferLease(
        _ lease: DownstreamLease,
        backend: DownstreamBackend,
        issue: DownstreamIssue,
        retryAfter: Int64,
        blocked: Bool
    ) async {
        _ = issue
        let now = Self.tick()
        let until = max(retryAfter, now)
        if blocked {
            blockedEngines[backend] = max(blockedEngines[backend] ?? 0, until)
            try? await ledger.block(lease, now: now, untilEligibleAt: until)
        } else {
            retryEngines[backend] = max(retryEngines[backend] ?? 0, until)
            try? await ledger.postpone(lease, now: now, untilEligibleAt: until)
        }
    }

    /// Applies the one reaction for `issue` and records the attempt. This is the
    /// only place a job is parked, split or sent to review.
    private func react(
        to issue: DownstreamIssue,
        lease: DownstreamLease,
        segments: [DownstreamSegmentRef],
        backend: DownstreamBackend,
        started: ContinuousClock.Instant,
        input: Int? = nil,
        output: Int? = nil
    ) async {
        let now = Self.tick()
        switch Self.reaction(for: issue, attempt: lease.attempt, jitter: jitter) {
        case .none:
            // Cancelled: publish nothing, write nothing. The lease expires and
            // `reclaimDeadLeases` requeues the range.
            break

        case .review:
            // Guardrail, refusal, ungrounded reply, or a split we can no longer
            // make. The permitted source is kept for the user: nothing is
            // retried automatically to get around a safety verdict.
            try? await ledger.markReview(lease, now: now)
            onSourceChanged(lease.source.sourceID)

        case .block:
            // The engine cannot answer right now. Stop spending requests on it
            // until a capability change, and park the backend.
            await deferLease(
                lease,
                backend: backend,
                issue: issue,
                retryAfter: now + Self.capabilityRecheckTicks,
                blocked: true
            )
            onSourceChanged(lease.source.sourceID)

        case .backoff(let delay):
            // Jittered backoff: the next drain before `retryAfter` stops at the
            // engine gate instead of turning a rate limit into a hot loop.
            await deferLease(
                lease,
                backend: backend,
                issue: issue,
                retryAfter: now + delay,
                blocked: false
            )

        case .split:
            if let children = Self.splitChildren(of: lease.core, width: planningWidth) {
                // The parent is never published as coverage itself; only its
                // disjoint children are.
                try? await ledger.supersede(lease, children: children, now: now)
            } else {
                // Too small to split, or the depth bound is reached.
                try? await ledger.markReview(lease, now: now)
            }
            onSourceChanged(lease.source.sourceID)
        }

        finish(
            lease,
            backend: backend,
            started: started,
            input: input,
            output: output,
            errorClass: Self.metricClass(issue)
        )
    }

    /// Records exactly one text-free metric for this attempt. Nothing here can
    /// carry a prompt, a transcript line, a name or a quote.
    private func finish(
        _ lease: DownstreamLease,
        backend: DownstreamBackend,
        started: ContinuousClock.Instant,
        input: Int? = nil,
        output: Int? = nil,
        errorClass: String? = nil
    ) {
        let metric = DownstreamRunMetric(
            jobID: lease.jobID,
            backend: backend,
            elapsedMilliseconds: Self.milliseconds(from: started, to: ContinuousClock().now),
            inputTokens: input,
            outputTokens: output,
            errorClass: errorClass,
            thermalState: environment.thermalState,
            completedAt: Date()
        )
        metrics.append(metric)
        if metrics.count > Self.metricRetention {
            metrics.removeFirst(metrics.count - Self.metricRetention)
        }
        onMetric(metric)
    }

    // MARK: - Backend routing

    /// The engine a run uses. The user's Settings choice is authoritative, the
    /// same rule summaries follow: Apple Intelligence unless they chose Qwen3.
    /// A build that cannot run Qwen never pretends otherwise — it reports the
    /// only engine it has instead of swapping engines at runtime.
    static func authoritativeBackend(hint: DownstreamBackend) async -> DownstreamBackend {
        _ = hint  // a caller hint never overrides the user's choice
        #if PERSONAL_BETA && canImport(MLXFoundationModels)
        let prefersApple = await SpeechEngineSettings.shared.prefersAppleIntelligence
        return prefersApple ? .apple : .qwen
        #else
        return .apple
        #endif
    }

    // MARK: - Issue mapping

    /// Maps anything a worker or the store throws onto the closed
    /// `DownstreamIssue` vocabulary. `DownstreamInference` already owns the
    /// model/framework mapping (availability, guardrail, refusal, context
    /// window, truncation, Qwen errors); this only adds the two guards the
    /// coordinator needs before delegating so both layers agree on one table.
    static func issue(from error: Error) -> DownstreamIssue {
        if let issue = error as? DownstreamIssue { return issue }
        if error is CancellationError { return .cancelled }
        return DownstreamInference.issue(from: error)
    }

    /// Maps a failure thrown by the ledger itself. The ledger's own error type
    /// is not part of the documented surface, so any unclassified store error
    /// becomes `.storeUnavailable` (short backoff) rather than being mistaken
    /// for a model failure and sent down the rate-limit ladder.
    static func storeIssue(from error: Error) -> DownstreamIssue {
        if let issue = error as? DownstreamIssue { return issue }
        if error is CancellationError { return .cancelled }
        return .storeUnavailable
    }

    /// Maps a failure from the `segmentText` provider. A provider that cannot
    /// hand back the exact revision the ref names leaves the range unrenderable
    /// against its snapshot: review, never a scan of different text. A provider
    /// may also throw a `DownstreamIssue` of its own, which is kept.
    static func textIssue(from error: Error) -> DownstreamIssue {
        if let issue = error as? DownstreamIssue { return issue }
        if error is CancellationError { return .cancelled }
        return .badReference
    }

    /// The fixed metric token for an issue. A closed mapping on purpose: a
    /// `String(describing:)` here would leak prompt text into diagnostics.
    static func metricClass(_ issue: DownstreamIssue) -> String {
        switch issue {
        case .unavailable: return "unavailable"
        case .assetsUnavailable: return "assetsUnavailable"
        case .unsupportedLanguage: return "unsupportedLanguage"
        case .rateLimited: return "rateLimited"
        case .contextExceeded: return "contextExceeded"
        case .truncatedOutput: return "truncatedOutput"
        case .badReference: return "badReference"
        case .guardrail: return "guardrail"
        case .refusal: return "refusal"
        case .cancelled: return "cancelled"
        case .storeUnavailable: return "storeUnavailable"
        case .unknown: return "unknown"
        }
    }

    // MARK: - Reactions

    /// The single failure → action table. Total: every issue class lands on
    /// exactly one reaction, so nothing can retry forever by accident.
    static func reaction(
        for issue: DownstreamIssue,
        attempt: Int,
        jitter: (Int64) -> Int64
    ) -> Reaction {
        switch issue {
        case .cancelled:
            return .none
        case .rateLimited:
            return .backoff(backoffDelay(attempt: attempt, jitter: jitter))
        case .storeUnavailable:
            return .backoff(storeRetryTicks)
        case .unavailable, .assetsUnavailable, .unsupportedLanguage:
            // Capability blockers: wait for the engine, do not spend requests.
            return .block
        case .guardrail, .refusal:
            // Never auto-retried: retrying to get past a safety verdict is
            // exactly the bypass this app must not do.
            return .review
        case .badReference:
            return .review
        case .contextExceeded, .truncatedOutput:
            return .split
        case .unknown:
            // Give it three tries, then ask the user instead of looping.
            return attempt >= 3
                ? .review
                : .backoff(backoffDelay(attempt: attempt, jitter: jitter))
        }
    }

    /// 30s → 2min → 10min, plus jitter, indexed by the ledger's attempt count.
    /// The ladder is capped, so a permanently failing row costs at most one
    /// request every ten minutes. `jitter` is injected so a host check can pin
    /// it; production passes the random ceiling from `init`.
    static func backoffDelay(attempt: Int, jitter: (Int64) -> Int64) -> Int64 {
        let index = min(max(attempt, 1), rateLimitLadderTicks.count) - 1
        return rateLimitLadderTicks[index] + jitter(maximumBackoffJitterTicks)
    }

    /// Two disjoint halves, or nil when the range cannot be split further.
    ///
    /// Depth is derived from the range's own length against the source width,
    /// so it needs no extra column: a 100-line source may split 100 → 50 → 25 →
    /// 13 and then stops. Superseding past that would multiply rows without
    /// buying a fitting prompt.
    static func splitChildren(of core: DownstreamCoreRange, width: Int) -> [DownstreamCoreRange]? {
        let length = core.hi - core.lo + 1
        guard length >= 2 else { return nil }
        guard splitDepth(of: core, width: width) < maximumSplitDepth else { return nil }
        let mid = core.lo + length / 2
        return [
            DownstreamCoreRange(
                meetingID: core.meetingID,
                generation: core.generation,
                lo: core.lo,
                hi: mid - 1
            ),
            DownstreamCoreRange(
                meetingID: core.meetingID,
                generation: core.generation,
                lo: mid,
                hi: core.hi
            )
        ]
    }

    static func splitDepth(of core: DownstreamCoreRange, width: Int) -> Int {
        let length = max(1, core.hi - core.lo + 1)
        guard width > length else { return 0 }
        let halvings = log2(Double(width) / Double(length))
        return max(0, Int(halvings.rounded(.up)))
    }

    // MARK: - Observation mapping

    /// Turns one validated pick into one observation, using the exact segment
    /// snapshot the model was shown.
    ///
    /// `clause` and `effectiveAt` stay nil here on purpose: the clause is
    /// rendered from the cited segment's own revision by the reader (the worker
    /// never re-authors transcript text), and a relative date like "tomorrow"
    /// is resolved against `captureZoneIdentifier` by the day-boundary resolver,
    /// not guessed at scan time.
    static func observation(
        from pick: DownstreamPick,
        lease: DownstreamLease,
        segments: [DownstreamSegmentRef]
    ) -> DownstreamObservation? {
        let index = pick.segmentIndex(in: lease.core)
        guard segments.indices.contains(index) else { return nil }

        var prior: Int?
        if let candidate = pick.priorSegmentIndex(in: lease.core),
           segments.indices.contains(candidate) {
            prior = candidate
        }

        return DownstreamObservation(
            runID: lease.jobID,
            triggerSegment: segments[index],
            priorIndex: prior,
            kind: pick.kind,
            trackKey: trackKey(
                sourceID: lease.source.sourceID,
                generation: lease.source.generation,
                anchor: prior ?? index
            ),
            clause: nil,
            effectiveAt: nil,
            learnedAt: Date()
        )
    }

    /// A provisional, content-free occurrence key.
    ///
    /// This build has no resolver, and the contract forbids inventing identity
    /// from bare words. So the key is derived from provenance only — source,
    /// generation, and the line the mention belongs to — and a mention that
    /// carries an earlier related line joins *that* line's key. That is enough
    /// for `DownstreamStateReducer` to move one track from pending to open when
    /// a commitment cites the request it answers, and it never puts transcript
    /// text in a key. A real resolver can re-key later without losing evidence.
    static func trackKey(sourceID: String, generation: Int, anchor: Int) -> String {
        "ds.\(sourceID).\(generation).\(anchor)"
    }

    // MARK: - Time and sizing

    /// Epoch seconds. The unit the ledger's `now:` uses (a fresh lease expires
    /// 30 ticks later), so retry ticks share it.
    static func tick(_ date: Date = Date()) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded(.down))
    }

    static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: end).components
        let value = components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
        return Int(max(0, value))
    }
}
