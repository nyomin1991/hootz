import Foundation

// Downstream orchestrator façade (Build 42).
//
// This is the single seam between the existing `SpeechProbe` library and the
// downstream pipeline. It owns one sidecar SQLite ledger per device, one
// coordinator, and the in-memory projection of {source id → segment text} the
// coordinator needs to render a window. Everything else (claims, leases,
// observation publication, search) lives in the three worker files.
//
// The feature is a runtime-gated opt-in and is OFF by default. Until a build
// flips `isEnabled`, every entry point below returns immediately, so this code
// is compiled into every target but changes no shipped behaviour.
//
// Known pilot limitations (kept explicit rather than hidden):
//   - The ledger is a sidecar (`downstream.sqlite3`) beside the existing
//     `HootzLibrary/library.sqlite3`, not literally the same database. Sharing
//     one file is the plan's eventual goal; a sidecar avoids a journal-mode
//     fight with the existing `DELETE`-mode envelope today.
//   - Adoption re-ingests a whole meeting on each transcript revision, which
//     wipes and re-queues its scan. Correct and conservative; per-neighbour
//     re-projection is a later optimization.
//   - Capture vs import time are both approximated from `meeting.createdAt`
//     until the leader pipeline exposes a true capture instant and zone.

actor DownstreamService {
    /// Singleton: one ledger and one coordinator for the whole app.
    static let shared = DownstreamService()

    /// How many transcript segments one locate core covers by default. A later
    /// build derives this from the token budget; for the pilot a fixed width
    /// keeps ingestion deterministic and under the 4K data ceiling.
    static let ingestWidth = 20

    /// Runtime gate, ON by default (the evidence-first pipeline is the shipped
    /// behaviour). A Settings toggle can still switch it off. Deliberately
    /// separate from `#if PERSONAL_BETA` so compile gates and the user-facing
    /// switch do not get confused. Never written = on.
    private static let enabledKey = "hootz.downstream.orchestration.enabled.v1"
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Registered by SpeechProbe at startup: invoked with a source id whenever
    /// that source's published evidence changed. The receiver re-checks
    /// coverage and persists reconciled occurrences once the change scan is
    /// complete. Read at fire time, so it reflects the current registration.
    static var onEvidenceReady: (@Sendable (String) -> Void)?

    // MARK: State

    private var database: DownstreamLedger?
    private var coordinator: DownstreamCoordinator?
    /// sourceID → segment index → transcript text, the render projection.
    private var textBySource: [String: [Int: String]] = [:]
    /// sourceID → the generation the projection above was built from, so a
    /// stale ref (a correction landed mid-scan) can be rejected by revision.
    private var textGeneration: [String: Int] = [:]

    // MARK: Entry points (fire-and-forget; safe from synchronous callers)

    static func noteCommitted(_ meeting: MeetingRecord) {
        guard isEnabled else { return }
        Task { await shared.adopt(meeting) }
    }

    /// A transcript correction or undo bumped the meeting's revision: re-ingest
    /// so a stale observation can never keep citing words that changed.
    static func noteRevised(_ meeting: MeetingRecord) {
        guard isEnabled else { return }
        Task { await shared.adopt(meeting) }
    }

    static func noteDeleted(meetingID: UUID) {
        guard isEnabled else { return }
        Task { await shared.forgetMeeting(meetingID) }
    }

    /// A library restore may add meetings this device had never seen; each one
    /// behaves like a fresh commit for downstream purposes.
    static func noteLibraryRestored(_ meetings: [MeetingRecord]) {
        guard isEnabled else { return }
        for meeting in meetings { noteCommitted(meeting) }
    }

    /// The engine became available or the user changed the Settings choice.
    static func noteCapabilityChanged() {
        guard isEnabled else { return }
        Task { await shared.workerDidChangeCapability() }
    }

    /// Foreground start: reclaim any lease a killed process left behind and
    /// forget the previous session's engine blockers.
    static func noteForeground() {
        guard isEnabled else { return }
        Task { await shared.foregroundDidBecomeActive() }
    }

    // MARK: Lifecycle

    private static var databaseURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "HootzLibrary")
            .appending(path: "downstream.sqlite3")
    }

    private static func sourceID(for meeting: MeetingRecord) -> String {
        "meeting.\(meeting.id.uuidString)"
    }

    private static func generation(for meeting: MeetingRecord) -> Int {
        // transcriptRevision counts every accepted correction/undo; +1 makes
        // the first commit generation 1, monotonic across revisions.
        (meeting.transcriptRevision ?? 0) + 1
    }

    private func ensureReady() throws -> (ledger: DownstreamLedger, coordinator: DownstreamCoordinator) {
        if let database, let coordinator { return (database, coordinator) }
        let ledger = try DownstreamLedger.open(at: Self.databaseURL)
        let coordinator = DownstreamCoordinator(
            ledger: ledger,
            segmentText: { [weak self] sourceID, ref in
                guard let self else { throw DownstreamIssue.badReference }
                return try await self.text(sourceID: sourceID, ref: ref)
            },
            // 0 disables the pre-flight split; the scan itself reports a real
            // context failure, which the coordinator maps to a split. Chosen
            // here so the façade stays backend-agnostic.
            contextTokens: 0,
            planningWidth: Self.ingestWidth,
            onMetric: { metric in
                Task { try? await ledger.writeMetric(metric) }
            },
            onSourceChanged: { sourceID in
                Self.onEvidenceReady?(sourceID)
            }
        )
        self.database = ledger
        self.coordinator = coordinator
        return (ledger, coordinator)
    }

    private func text(sourceID: String, ref: DownstreamSegmentRef) throws -> String {
        guard textGeneration[sourceID] == ref.revision,
              let text = textBySource[sourceID]?[ref.index] else {
            throw DownstreamIssue.badReference
        }
        return text
    }

    // MARK: Adoption

    /// Ingests one meeting's current transcript as a downstream source and
    /// drains its backlog. Idempotent per generation; a stale generation is
    /// rejected by the ledger and leaves the previous snapshot intact.
    func adopt(_ meeting: MeetingRecord) async {
        guard DownstreamService.isEnabled else { return }
        let segments = meeting.segments
        guard !segments.isEmpty else { return }
        do {
            let (ledger, coordinator) = try ensureReady()
            let sourceID = Self.sourceID(for: meeting)
            let generation = Self.generation(for: meeting)
            let lines: [DownstreamLine] = segments.enumerated().map { index, segment in
                DownstreamLine(
                    ref: DownstreamSegmentRef(
                        segmentID: segment.id,
                        index: index,
                        revision: generation,
                        speakerOrdinal: segment.speakerOrdinal,
                        startSeconds: segment.timing?.start,
                        endSeconds: segment.timing?.end
                    ),
                    text: segment.text
                )
            }
            let source = DownstreamSourceIdentity(
                meetingID: meeting.id,
                sourceID: sourceID,
                generation: generation,
                captureInstant: meeting.createdAt,
                captureZoneIdentifier: nil,
                importedAt: meeting.createdAt
            )
            // Ingest first; replace the projection only after the store
            // accepted the new generation, so a rejected or failed ingest can
            // never leave the in-memory text pointing at a different revision.
            try await ledger.ingest(source, lines: lines, width: Self.ingestWidth)
            textBySource[sourceID] = Dictionary(
                uniqueKeysWithValues: lines.map { ($0.ref.index, $0.text) }
            )
            textGeneration[sourceID] = generation
            await coordinator.runBacklogged(from: sourceID)
        } catch {
            // Adoption is best-effort per meeting; a storage failure leaves the
            // meeting searchable by the existing path and never blocks a commit.
        }
    }

    func forgetMeeting(_ meetingID: UUID) async {
        let sourceID = "meeting.\(meetingID.uuidString)"
        textBySource[sourceID] = nil
        textGeneration[sourceID] = nil
        try? await database?.forget(sourceID: sourceID)
    }

    func foregroundDidBecomeActive() async {
        await coordinator?.foregroundDidBecomeActive()
    }

    func workerDidChangeCapability() async {
        await coordinator?.capabilityDidChange()
    }

    // MARK: Queries (read by Today/Summary in a later slice)

    func coverage(sourceID: String) async -> DownstreamCoverage {
        guard DownstreamService.isEnabled else { return DownstreamCoverage(done: 0, total: 0) }
        return await database?.coverage(sourceID: sourceID) ?? DownstreamCoverage(done: 0, total: 0)
    }

    func backlog(sourceID: String) async -> DownstreamBacklogSummary {
        guard DownstreamService.isEnabled, let database else { return .clear }
        return DownstreamCoordinator.backlog(from: await database.coverage(sourceID: sourceID))
    }

    func search(_ phrase: String) async -> [DownstreamSegmentRef] {
        guard DownstreamService.isEnabled else { return [] }
        return await database?.search(phrase) ?? []
    }

    func occurrences(sourceID: String) async -> [DownstreamWriteback.Occurrence] {
        guard DownstreamService.isEnabled, let database else { return [] }
        return DownstreamWriteback.occurrences(await database.observations(sourceID: sourceID))
    }

    func summaryLines(sourceID: String) async -> String {
        DownstreamWriteback.summaryLines(await occurrences(sourceID: sourceID))
    }

    /// Reconciles a source's observations into persistent occurrences with
    /// stable ids (idempotent upserts). No model, no speculative linking.
    func reconcile(sourceID: String) async {
        guard DownstreamService.isEnabled, let database else { return }
        let stored = await database.observations(sourceID: sourceID)
        guard !stored.isEmpty else { return }
        for row in DownstreamWriteback.reconcile(stored, sourceID: sourceID) {
            try? await database.upsertOccurrence(row)
        }
    }

    /// Drains one source's backlog now (a "Process now" action), waking the
    /// coordinator's run loop for that source. No-op when disabled or nothing
    /// is queued; safe to call repeatedly.
    func processNow(sourceID: String) async {
        guard DownstreamService.isEnabled, let coordinator else { return }
        await coordinator.runBacklogged(from: sourceID)
    }

    /// Every reconciled occurrence across sources, for Ask and the mind map.
    func occurrences() async -> [DownstreamOccurrence] {
        await database?.occurrences() ?? []
    }

    /// Relation edges (empty until the model-assisted resolve populates them).
    func relations() async -> [DownstreamRelation] {
        await database?.relations() ?? []
    }
}