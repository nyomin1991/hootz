import Foundation
import SQLite3

// Downstream orchestrator ledger (Build 42).
//
// This file is the durable, transactional half of the downstream pipeline: it
// owns the SQLite connection, ingestion of a source snapshot, range jobs and
// their leases, validated observation publication, reconciliation events and
// indexed search. It is deliberately free of any model call and SwiftUI.
//
// The reference behaviour is replay.py; the shared vocabulary lives in
// DownstreamModels.swift and is never re-declared here.
//
// Invariants kept by every mutating operation:
// - One SQLite connection is confined to this actor, so actor isolation is the
//   serialized write boundary. Multi-statement writes use BEGIN IMMEDIATE and
//   roll back as a unit on any validation or storage failure.
// - A source is immutable per generation. Ingesting a generation that is not
//   strictly newer than the stored one throws; a newer generation erases the
//   previous turns, jobs and observations (via rec's cascading foreign keys)
//   and the matching search rows before inserting its replacement.
// - A lease is the tuple (job id, attempt, random token, process owner,
//   stage, source revision, lo...hi). It is valid only while the job is
//   running, the attempt and token match, the expiry has not passed, and the
//   source still holds the same revision. Every commit re-checks all of them
//   inside the write transaction, so a stale or late result cannot publish.
// - Index ranges are inclusive lo...hi over 0-based segment indices. Prior
//   references must point strictly earlier than the trigger and no more than
//   two segments before the core floor. Observations are deduplicated on
//   (job, trigger index, track key, kind) by INSERT OR IGNORE.
// - FTS5 is probed best-effort when the database is opened. If the shipping
//   SQLite build lacks FTS5, `ftsAvailable` is false, nothing crashes, all
//   ordinary writes still work, and search falls back to LIKE.

/// Completed versus total indexed segment weight for one source, plus the
/// per-state pendings the UI surfaces. `done` is the sum over done jobs;
/// `total`, `queued`, `running`, `blocked` and `review` all exclude superseded
/// parents so a range replaced by children is never counted twice. Defaulted
/// fields keep the two-field literal `DownstreamCoverage(done:total:)` valid in
/// callers and tests.
struct DownstreamCoverage: Equatable, Sendable {
    var done: Int
    var total: Int
    var queued: Int = 0
    var running: Int = 0
    var blocked: Int = 0
    var review: Int = 0

    /// Progress equality only: `done`/`total` describe how much of a source has
    /// been scanned. `queued`/`running`/`blocked`/`review` are UI projections of
    /// the same weight and are deliberately not compared, so the two-field
    /// literal `DownstreamCoverage(done:total:)` behaves as the tests expect.
    static func == (lhs: DownstreamCoverage, rhs: DownstreamCoverage) -> Bool {
        lhs.done == rhs.done && lhs.total == rhs.total
    }
}

/// A leased unit of work. Every field is part of the ownership proof: a
/// fresher claim bumps `attempt` and replaces `token`, a new generation
/// replaces the job row, and expiry turns `until` past the caller's tick.
struct DownstreamLease: Sendable {
    let jobID: Int64
    let token: String
    let source: DownstreamSourceIdentity
    let stage: DownstreamJobStage
    /// Inclusive `lo...hi` in 0-based segment indices.
    let core: DownstreamCoreRange
    let attempt: Int
}

struct DownstreamLedgerError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// SQLite-backed store for downstream sources, indexed turns, scan jobs,
/// leases and verified observations. All calls are serialized by the actor;
/// every method that writes uses a short BEGIN IMMEDIATE transaction.
actor DownstreamLedger {
    private let database: OpaquePointer
    /// Random per-open identity. A running job stamped by another open (an
    /// earlier process) is reclaimable even when its stored expiry tick has
    /// not been reached yet.
    private let processToken: String
    private let supportsFTS: Bool

    /// `true` when this build created/opened the FTS5 search table. When
    /// false, search transparently falls back to LIKE; no ordinary write
    /// depends on FTS5 being present.
    nonisolated var ftsAvailable: Bool { supportsFTS }

    private init(database: OpaquePointer, supportsFTS: Bool) {
        self.database = database
        self.supportsFTS = supportsFTS
        self.processToken = UUID().uuidString
    }

    deinit {
        sqlite3_close(database)
    }

    // MARK: - Opening and schema

    /// Opens (creating if needed) the ledger at `url`. `reset` removes the
    /// main database and its WAL/journal sidecars first; it is intended for
    /// tests and explicit rebuilds, never for a live library.
    static func open(at url: URL, reset: Bool = false) throws -> DownstreamLedger {
        let manager = FileManager.default
        try manager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if reset {
            for path in [url.path, url.path + "-wal", url.path + "-shm", url.path + "-journal"]
            where manager.fileExists(atPath: path) {
                do {
                    try manager.removeItem(atPath: path)
                } catch {
                    throw DownstreamLedgerError(
                        message: "The downstream ledger could not be reset: \(error.localizedDescription)"
                    )
                }
            }
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard result == SQLITE_OK, let database = handle else {
            let message = result == SQLITE_OK
                ? "The database pointer was invalid."
                : String(cString: sqlite3_errstr(result))
            sqlite3_close(handle)
            throw DownstreamLedgerError(message: "The downstream ledger could not be opened: \(message)")
        }
        do {
            sqlite3_busy_timeout(database, 5_000)
            try exec(database, "PRAGMA foreign_keys = ON;")
            try exec(database, "PRAGMA journal_mode = WAL;")
            try createSchema(database)
            let fts: Bool
            do {
                // Best-effort: a build without FTS5 must still run ordinary
                // writes, and search falls back to LIKE.
                try exec(
                    database,
                    "CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(r UNINDEXED, n UNINDEXED, words);"
                )
                fts = true
            } catch {
                fts = false
            }
            return DownstreamLedger(database: database, supportsFTS: fts)
        } catch {
            sqlite3_close(database)
            throw error
        }
    }

    /// Reference tables (rec, turn, job, obs, timeline), the best-effort FTS
    /// table, and the additive production tables occurrence / relation /
    /// review / run_metric. The production tables are empty-body in this
    /// slice but follow the contract field lists and foreign-key rules.
    private static func createSchema(_ database: OpaquePointer) throws {
        try exec(
            database,
            """
            CREATE TABLE IF NOT EXISTS rec (
                id TEXT PRIMARY KEY,
                rev INTEGER NOT NULL,
                meeting_id TEXT NOT NULL,
                capture_instant REAL,
                capture_zone TEXT,
                imported_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS turn (
                r TEXT NOT NULL REFERENCES rec(id) ON DELETE CASCADE,
                n INTEGER NOT NULL,
                t INTEGER NOT NULL,
                words TEXT NOT NULL,
                segment_id TEXT NOT NULL,
                seg_revision INTEGER NOT NULL,
                speaker_ordinal INTEGER,
                start_seconds REAL,
                end_seconds REAL,
                PRIMARY KEY (r, n)
            );

            CREATE TABLE IF NOT EXISTS job (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                r TEXT NOT NULL REFERENCES rec(id) ON DELETE CASCADE,
                rev INTEGER NOT NULL,
                stage TEXT NOT NULL DEFAULT 'locate',
                lo INTEGER NOT NULL,
                hi INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'queued',
                attempt INTEGER NOT NULL DEFAULT 0,
                until INTEGER NOT NULL DEFAULT 0,
                lease_token TEXT,
                lease_owner TEXT,
                retry_after INTEGER NOT NULL DEFAULT 0,
                parent INTEGER REFERENCES job(id) ON DELETE CASCADE,
                backend TEXT,
                UNIQUE (r, rev, stage, lo, hi)
            );

            CREATE TABLE IF NOT EXISTS obs (
                j INTEGER NOT NULL REFERENCES job(id) ON DELETE CASCADE,
                n INTEGER NOT NULL,
                k TEXT NOT NULL,
                kind TEXT NOT NULL,
                prior INTEGER,
                run_id INTEGER NOT NULL DEFAULT 0,
                clause TEXT,
                effective_at REAL,
                learned_at REAL NOT NULL DEFAULT 0,
                segment_id TEXT,
                segment_revision INTEGER NOT NULL DEFAULT 0,
                speaker_ordinal INTEGER,
                start_seconds REAL,
                end_seconds REAL,
                PRIMARY KEY (j, n, k, kind)
            );

            CREATE TABLE IF NOT EXISTS highlight (
                j INTEGER NOT NULL REFERENCES job(id) ON DELETE CASCADE,
                n INTEGER NOT NULL,
                kind TEXT NOT NULL,
                PRIMARY KEY (j, n, kind)
            );

            CREATE VIEW IF NOT EXISTS timeline AS
                SELECT o.k, o.kind, t.t, t.r, t.n, t.words, o.prior
                FROM obs o
                JOIN job j ON j.id = o.j
                JOIN turn t ON t.r = j.r AND t.n = o.n
                WHERE j.state IN ('done', 'empty');

            CREATE TABLE IF NOT EXISTS occurrence (
                id TEXT PRIMARY KEY,
                project TEXT,
                subject TEXT NOT NULL,
                state TEXT NOT NULL,
                confirmed_owner TEXT
            );

            CREATE TABLE IF NOT EXISTS relation (
                from_id TEXT NOT NULL REFERENCES occurrence(id) ON DELETE CASCADE,
                to_id TEXT NOT NULL REFERENCES occurrence(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,
                support TEXT NOT NULL DEFAULT '[]',
                confirmed INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (from_id, to_id, kind)
            );

            CREATE TABLE IF NOT EXISTS review (
                id TEXT PRIMARY KEY,
                observation_field TEXT NOT NULL,
                previous_value TEXT,
                replacement_value TEXT,
                suppressed INTEGER NOT NULL DEFAULT 0,
                reviewed_at REAL NOT NULL
            );

            CREATE TABLE IF NOT EXISTS run_metric (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                job_id INTEGER NOT NULL REFERENCES job(id) ON DELETE CASCADE,
                backend TEXT NOT NULL,
                elapsed_ms INTEGER NOT NULL,
                input_tokens INTEGER,
                output_tokens INTEGER,
                error_class TEXT,
                thermal_state TEXT,
                completed_at REAL NOT NULL
            );
            """
        )
    }

    // MARK: - Ingestion and segment lookup

    /// Replaces the indexed snapshot of `source` with `lines`, each a stable
    /// provenance ref plus its exact transcript text. The text is what search
    /// indexes; the ref is what conclusions cite.
    ///
    /// Rejects empty sources/segment lists, a width below one, non-contiguous
    /// 0-based indices, and any generation that is not strictly newer than
    /// the stored one. Jobs are created for every stride of `width` over the
    /// 0-based segment list with inclusive `hi = min(lo + width - 1, count - 1)`.
    func ingest(_ source: DownstreamSourceIdentity, lines: [DownstreamLine], width: Int) throws {
        guard !source.sourceID.isEmpty else {
            throw DownstreamLedgerError(message: "A downstream source needs a non-empty source ID.")
        }
        guard width >= 1 else {
            throw DownstreamLedgerError(message: "A downstream ingest width must be at least one segment.")
        }
        guard !lines.isEmpty else {
            throw DownstreamLedgerError(message: "A downstream source needs at least one indexed segment.")
        }
        let ordered = lines.sorted { $0.ref.index < $1.ref.index }
        for (position, line) in ordered.enumerated() where line.ref.index != position {
            throw DownstreamLedgerError(
                message: "Downstream segments must use contiguous 0-based indices (expected \(position), got \(line.ref.index))."
            )
        }
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        if let existing = try storedRevision(sourceID: source.sourceID), source.generation <= existing {
            throw DownstreamLedgerError(
                message: "Downstream source \(source.sourceID) already has revision \(existing); generation \(source.generation) is stale."
            )
        }
        if supportsFTS {
            try deleteSearchRows(sourceID: source.sourceID)
        }
        // Deleting rec cascades turns, jobs and observations for this source
        // only; production rows keyed to jobs follow via run_metric.
        try execute(
            "DELETE FROM rec WHERE id = ?;",
            failure: "The previous downstream source snapshot could not be cleared"
        ) { statement in
            Self.bindText(statement, 1, source.sourceID)
        }
        try execute(
            """
            INSERT INTO rec (id, rev, meeting_id, capture_instant, capture_zone, imported_at)
            VALUES (?, ?, ?, ?, ?, ?);
            """,
            failure: "The downstream source metadata could not be stored"
        ) { statement in
            Self.bindText(statement, 1, source.sourceID)
                && Self.bindInt(statement, 2, source.generation)
                && Self.bindText(statement, 3, source.meetingID.uuidString)
                && Self.bindOptionalDate(statement, 4, source.captureInstant)
                && Self.bindOptionalText(statement, 5, source.captureZoneIdentifier)
                && Self.bindDate(statement, 6, source.importedAt)
        }
        try insertTurns(ordered, sourceID: source.sourceID)
        try insertJobs(for: source, count: ordered.count, width: width)
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
    }

    /// Returns the stored segments for a source generation in index order, or
    /// an empty list when that source/generation is not the current snapshot.
    func segments(sourceID: String, generation: Int) throws -> [DownstreamSegmentRef] {
        var statement: OpaquePointer?
        let sql = """
            SELECT t.segment_id, t.n, t.seg_revision, t.speaker_ordinal, t.start_seconds, t.end_seconds
            FROM turn t
            JOIN rec r ON r.id = t.r
            WHERE t.r = ? AND r.rev = ?
            ORDER BY t.t ASC, t.n ASC;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream segments could not be read: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, sourceID), Self.bindInt(statement, 2, generation) else {
            throw DownstreamLedgerError(
                message: "The downstream segments query could not be bound: \(Self.errorMessage(database))"
            )
        }
        var rows: [DownstreamSegmentRef] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append(Self.readSegment(statement))
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream segments could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    private func storedRevision(sourceID: String) throws -> Int? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "SELECT rev FROM rec WHERE id = ?;", -1, &statement, nil
        ) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream source revision could not be read: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, sourceID) else {
            throw DownstreamLedgerError(
                message: "The downstream source revision query could not be bound: \(Self.errorMessage(database))"
            )
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return Int(sqlite3_column_int64(statement, 0))
        case SQLITE_DONE:
            return nil
        default:
            throw DownstreamLedgerError(
                message: "The downstream source revision could not be read: \(Self.errorMessage(database))"
            )
        }
    }

    private func insertTurns(_ lines: [DownstreamLine], sourceID: String) throws {
        var statement: OpaquePointer?
        let sql = """
            INSERT INTO turn (r, n, t, words, segment_id, seg_revision, speaker_ordinal, start_seconds, end_seconds)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream turn rows could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        for line in lines {
            let segment = line.ref
            // Index the exact transcript text (untrusted, stored verbatim for
            // search); the provenance fields come from the ref.
            guard Self.bindText(statement, 1, sourceID),
                  Self.bindInt(statement, 2, segment.index),
                  Self.bindInt(statement, 3, segment.index),
                  Self.bindText(statement, 4, line.text),
                  Self.bindText(statement, 5, segment.segmentID),
                  Self.bindInt(statement, 6, segment.revision),
                  Self.bindOptionalInt(statement, 7, segment.speakerOrdinal),
                  Self.bindOptionalDouble(statement, 8, segment.startSeconds),
                  Self.bindOptionalDouble(statement, 9, segment.endSeconds) else {
                throw DownstreamLedgerError(
                    message: "A downstream turn row could not be bound: \(Self.errorMessage(database))"
                )
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DownstreamLedgerError(
                    message: "A downstream turn row could not be written: \(Self.errorMessage(database))"
                )
            }
            sqlite3_reset(statement)
        }
        if supportsFTS {
            try insertSearchRows(lines, sourceID: sourceID)
        }
    }

    private func insertSearchRows(_ lines: [DownstreamLine], sourceID: String) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "INSERT INTO search (r, n, words) VALUES (?, ?, ?);", -1, &statement, nil
        ) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream search rows could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        for line in lines {
            guard Self.bindText(statement, 1, sourceID),
                  Self.bindInt(statement, 2, line.ref.index),
                  Self.bindText(statement, 3, line.text) else {
                throw DownstreamLedgerError(
                    message: "A downstream search row could not be bound: \(Self.errorMessage(database))"
                )
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DownstreamLedgerError(
                    message: "A downstream search row could not be written: \(Self.errorMessage(database))"
                )
            }
            sqlite3_reset(statement)
        }
    }

    private func insertJobs(for source: DownstreamSourceIdentity, count: Int, width: Int) throws {
        var statement: OpaquePointer?
        let sql = """
            INSERT INTO job (r, rev, stage, lo, hi, state, attempt, until)
            VALUES (?, ?, ?, ?, ?, 'queued', 0, 0);
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream job rows could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        // The change scan and the lower-priority knowledge sweep enqueue over
        // the same disjoint cores; the per-stage UNIQUE key lets them coexist,
        // and coverage counts each stage separately.
        for stage in [DownstreamJobStage.locate, .highlight] {
            var lo = 0
            while lo < count {
                let hi = min(lo + width - 1, count - 1)
                guard Self.bindText(statement, 1, source.sourceID),
                      Self.bindInt(statement, 2, source.generation),
                      Self.bindText(statement, 3, stage.rawValue),
                      Self.bindInt(statement, 4, lo),
                      Self.bindInt(statement, 5, hi) else {
                    throw DownstreamLedgerError(
                        message: "A downstream job row could not be bound: \(Self.errorMessage(database))"
                    )
                }
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw DownstreamLedgerError(
                        message: "A downstream job row could not be written: \(Self.errorMessage(database))"
                    )
                }
                sqlite3_reset(statement)
                lo += width
            }
        }
    }

    // MARK: - Claims, ownership and publication

    /// Leases the first eligible job for `stage` ordered by (source, lo):
    /// queued jobs, or running jobs whose lease has expired (`until <= now`).
    /// A claim always bumps `attempt`, installs a fresh random token, stamps
    /// the current process owner, and expires 30 ticks later.
    func claim(now: Int64, stage: DownstreamJobStage) -> DownstreamLease? {
        do {
            try Self.exec(database, "BEGIN IMMEDIATE;")
            var transactionOpen = true
            defer {
                if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
            }
            guard let candidate = try nextClaimCandidate(now: now, stage: stage) else {
                try Self.exec(database, "ROLLBACK;")
                transactionOpen = false
                return nil
            }
            let attempt = candidate.attempt + 1
            let token = UUID().uuidString
            let until = now + 30
            try execute(
                """
                UPDATE job
                SET state = 'running', attempt = ?, until = ?, lease_token = ?, lease_owner = ?
                WHERE id = ?;
                """,
                failure: "The downstream job lease could not be written"
            ) { statement in
                Self.bindInt(statement, 1, attempt)
                    && Self.bindInt64(statement, 2, until)
                    && Self.bindText(statement, 3, token)
                    && Self.bindText(statement, 4, self.processToken)
                    && Self.bindInt64(statement, 5, candidate.jobID)
            }
            try Self.exec(database, "COMMIT;")
            transactionOpen = false
            let source = DownstreamSourceIdentity(
                meetingID: candidate.meetingID,
                sourceID: candidate.sourceID,
                generation: candidate.generation,
                captureInstant: candidate.captureInstant,
                captureZoneIdentifier: candidate.captureZoneIdentifier,
                importedAt: candidate.importedAt
            )
            let core = DownstreamCoreRange(
                meetingID: candidate.meetingID,
                generation: candidate.generation,
                lo: candidate.lo,
                hi: candidate.hi
            )
            return DownstreamLease(
                jobID: candidate.jobID,
                token: token,
                source: source,
                stage: stage,
                core: core,
                attempt: attempt
            )
        } catch {
            return nil
        }
    }

    /// Non-mutating ownership check: the job is still running with the same
    /// attempt, token, process owner, stage, source revision and core, and
    /// its lease has not expired at `now`.
    func stillOwns(_ lease: DownstreamLease, now: Int64) -> Bool {
        (try? ownsLocked(lease, now: now)) ?? false
    }

    /// Validates every observation against the leased core and then writes
    /// them plus the job's `done` state in one transaction.
    ///
    /// Validation: the trigger index must be inside `lo...hi`, the kind must
    /// be a known non-empty wire value, and a non-nil prior index must satisfy
    /// `max(0, lo - 2) <= prior < trigger`. Any invalid observation throws and
    /// rolls back the whole batch (no partial publish). A stale/expired lease
    /// returns `false` without writing. An empty valid list still marks the
    /// range done.
    func publish(
        _ lease: DownstreamLease,
        observations: [DownstreamObservation],
        now: Int64
    ) throws -> Bool {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        guard try ownsLocked(lease, now: now) else {
            // Late/cancelled/edited work never commits; re-checking ownership
            // is non-mutating and simply reports stale.
            try Self.exec(database, "ROLLBACK;")
            transactionOpen = false
            return false
        }
        for observation in observations {
            let triggerIndex = observation.triggerSegment.index
            guard triggerIndex >= lease.core.lo, triggerIndex <= lease.core.hi else {
                throw DownstreamLedgerError(
                    message: "Observation trigger \(triggerIndex) is outside core \(lease.core.lo)...\(lease.core.hi)."
                )
            }
            guard !observation.kind.rawValue.isEmpty else {
                throw DownstreamLedgerError(message: "An observation kind cannot be empty.")
            }
            if let prior = observation.priorIndex {
                let floor = max(0, lease.core.lo - 2)
                guard prior >= floor, prior < triggerIndex else {
                    throw DownstreamLedgerError(
                        message: "Observation prior \(prior) is not an earlier reference within \(floor)..<\(triggerIndex)."
                    )
                }
            }
        }
        try insertObservations(observations, jobID: lease.jobID)
        let finalState = observations.isEmpty ? DownstreamJobState.empty : .done
        try execute(
            "UPDATE job SET state = ?, lease_token = NULL, lease_owner = NULL, until = 0 WHERE id = ?;",
            failure: "The downstream job could not be marked done"
        ) { statement in
            Self.bindText(statement, 1, finalState.rawValue) && Self.bindInt64(statement, 2, lease.jobID)
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
        return true
    }

    /// Validates and stores one highlight sweep's reply for the leased range.
    /// Each highlight's 1-based line must resolve inside the core; the resolved
    /// 0-based index and its kind are deduplicated on (job, index, kind). An
    /// empty valid reply records `empty` (scanned, nothing salient), never
    /// "nothing happened". A stale or expired lease returns false.
    func publishHighlights(
        _ lease: DownstreamLease,
        highlights: [DownstreamHighlight],
        now: Int64
    ) throws -> Bool {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        guard try ownsLocked(lease, now: now) else {
            try Self.exec(database, "ROLLBACK;")
            transactionOpen = false
            return false
        }
        for highlight in highlights {
            let index = highlight.segmentIndex(in: lease.core)
            guard index >= lease.core.lo, index <= lease.core.hi else {
                throw DownstreamLedgerError(
                    message: "Highlight line \(highlight.line) falls outside core \(lease.core.lo)...\(lease.core.hi)."
                )
            }
        }
        if !highlights.isEmpty {
            var statement: OpaquePointer?
            let sql = "INSERT OR IGNORE INTO highlight (j, n, kind) VALUES (?, ?, ?);"
            guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw DownstreamLedgerError(
                    message: "The downstream highlight insert could not be prepared: \(Self.errorMessage(database))"
                )
            }
            defer { sqlite3_finalize(statement) }
            for highlight in highlights {
                let index = highlight.segmentIndex(in: lease.core)
                guard Self.bindInt64(statement, 1, lease.jobID),
                      Self.bindInt(statement, 2, index),
                      Self.bindText(statement, 3, highlight.kind.rawValue) else {
                    throw DownstreamLedgerError(
                        message: "A downstream highlight could not be bound: \(Self.errorMessage(database))"
                    )
                }
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw DownstreamLedgerError(
                        message: "A downstream highlight could not be written: \(Self.errorMessage(database))"
                    )
                }
                sqlite3_reset(statement)
            }
        }
        let finalState = highlights.isEmpty ? DownstreamJobState.empty : .done
        try execute(
            "UPDATE job SET state = ?, lease_token = NULL, lease_owner = NULL, until = 0 WHERE id = ?;",
            failure: "The downstream highlight job could not be marked done"
        ) { statement in
            Self.bindText(statement, 1, finalState.rawValue) && Self.bindInt64(statement, 2, lease.jobID)
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
        return true
    }

    /// Stored highlight observations in source order, as `(kind, index)`, from
    /// completed (done/empty) sweep jobs. Empty on any read failure — the
    /// highlight sweep is advisory, never a gate on search or search recovery.
    func highlights(sourceID: String) -> [(kind: DownstreamHighlightKind, index: Int)] {
        (try? highlightsQuery(sourceID: sourceID)) ?? []
    }

    private func highlightsQuery(sourceID: String) throws -> [(kind: DownstreamHighlightKind, index: Int)] {
        var statement: OpaquePointer?
        let sql = """
            SELECT h.kind, h.n
            FROM highlight h
            JOIN job j ON j.id = h.j
            WHERE j.r = ? AND j.state IN ('done', 'empty')
            ORDER BY j.lo ASC, h.n ASC;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream highlights could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, sourceID) else {
            throw DownstreamLedgerError(
                message: "The downstream highlights query could not be bound: \(Self.errorMessage(database))"
            )
        }
        var rows: [(kind: DownstreamHighlightKind, index: Int)] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let kind = DownstreamHighlightKind(rawValue: Self.textColumn(statement, 0)) {
                rows.append((kind: kind, index: Int(sqlite3_column_int64(statement, 1))))
            }
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream highlights could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    /// Replaces the running parent job with disjoint queued children inside
    /// its core. The parent becomes `superseded` so its lease can never
    /// publish; children inherit the source, generation and stage. A stale
    /// lease, out-of-core child, mismatched generation, or overlapping
    /// children throw and roll back the whole transaction.
    func supersede(_ lease: DownstreamLease, children: [DownstreamCoreRange], now: Int64) throws {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        guard try ownsLocked(lease, now: now) else {
            throw DownstreamLedgerError(message: "A superseded job lease is stale and cannot commit children.")
        }
        guard !children.isEmpty else {
            throw DownstreamLedgerError(message: "Superseding a job requires at least one child core.")
        }
        let ordered = children.sorted { $0.lo < $1.lo }
        for child in ordered {
            guard child.meetingID == lease.core.meetingID, child.generation == lease.core.generation else {
                throw DownstreamLedgerError(message: "A child core does not belong to the leased source generation.")
            }
            guard child.lo <= child.hi, child.lo >= lease.core.lo, child.hi <= lease.core.hi else {
                throw DownstreamLedgerError(
                    message: "Child core \(child.lo)...\(child.hi) is not bounded by parent \(lease.core.lo)...\(lease.core.hi)."
                )
            }
        }
        for (lhs, rhs) in zip(ordered, ordered.dropFirst()) where rhs.lo <= lhs.hi {
            throw DownstreamLedgerError(message: "Superseding children must be disjoint cores.")
        }
        try execute(
            "UPDATE job SET state = 'superseded', lease_token = NULL, lease_owner = NULL, until = 0 WHERE id = ?;",
            failure: "The parent downstream job could not be marked superseded"
        ) { statement in
            Self.bindInt64(statement, 1, lease.jobID)
        }
        for child in ordered {
            try execute(
                """
                INSERT INTO job (r, rev, stage, lo, hi, state, attempt, until, parent)
                VALUES (?, ?, ?, ?, ?, 'queued', 0, 0, ?);
                """,
                failure: "A child downstream job could not be queued"
            ) { statement in
                Self.bindText(statement, 1, lease.source.sourceID)
                    && Self.bindInt(statement, 2, lease.source.generation)
                    && Self.bindText(statement, 3, lease.stage.rawValue)
                    && Self.bindInt(statement, 4, child.lo)
                    && Self.bindInt(statement, 5, child.hi)
                    && Self.bindInt64(statement, 6, lease.jobID)
            }
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
    }

    /// Marks the leased range as a review gap (needs the user). Only the
    /// current live lease may do so; a stale lease throws.
    func markReview(_ lease: DownstreamLease, now: Int64) throws {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        guard try ownsLocked(lease, now: now) else {
            throw DownstreamLedgerError(message: "A review gap cannot be recorded by a stale lease.")
        }
        try execute(
            "UPDATE job SET state = 'review', lease_token = NULL, lease_owner = NULL, until = 0 WHERE id = ?;",
            failure: "The downstream job could not be marked for review"
        ) { statement in
            Self.bindInt64(statement, 1, lease.jobID)
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
    }

    /// Parks a failed attempt for a jittered retry: returns the leased job to
    /// `queued` with `retry_after` set to `untilEligibleAt` (an absolute tick),
    /// clearing the lease so the loop stops spending requests on it until the
    /// tick passes. Only the live lease may do so; a stale lease throws.
    func postpone(_ lease: DownstreamLease, now: Int64, untilEligibleAt: Int64) throws {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        guard try ownsLocked(lease, now: now) else {
            throw DownstreamLedgerError(message: "A failed attempt cannot be parked by a stale lease.")
        }
        try execute(
            """
            UPDATE job
            SET state = 'queued', lease_token = NULL, lease_owner = NULL, until = 0, retry_after = ?
            WHERE id = ?;
            """,
            failure: "The downstream job could not be postponed"
        ) { statement in
            Self.bindInt64(statement, 1, untilEligibleAt) && Self.bindInt64(statement, 2, lease.jobID)
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
    }

    /// Parks the leased job as a durable `blocked` range after an engine-level
    /// capability failure. Distinct from `postpone`: it is released by
    /// `unblockBlocked` on a capability change, not by a time-out alone.
    func block(_ lease: DownstreamLease, now: Int64, untilEligibleAt: Int64) throws {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        guard try ownsLocked(lease, now: now) else {
            throw DownstreamLedgerError(message: "A blocked range cannot be recorded by a stale lease.")
        }
        try execute(
            """
            UPDATE job
            SET state = 'blocked', lease_token = NULL, lease_owner = NULL, until = 0, retry_after = ?
            WHERE id = ?;
            """,
            failure: "The downstream job could not be marked blocked"
        ) { statement in
            Self.bindInt64(statement, 1, untilEligibleAt) && Self.bindInt64(statement, 2, lease.jobID)
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
    }

    /// Releases every `blocked` job back to `queued` with no retry delay, for
    /// a capability change (a refreshed engine, changed Settings selection, or
    /// restored assets). Never throws; a failed write rolls back and leaves
    /// the rows for the next recheck.
    func unblockBlocked() {
        do {
            try Self.exec(database, "BEGIN IMMEDIATE;")
            var transactionOpen = true
            defer {
                if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
            }
            try execute(
                "UPDATE job SET state = 'queued', retry_after = 0 WHERE state = 'blocked';",
                failure: "Blocked downstream jobs could not be released"
            )
            try Self.exec(database, "COMMIT;")
            transactionOpen = false
        } catch {
            // Best-effort; the transaction defer above rolled back.
        }
    }

    /// Persists one text-free run metric. No transcript text, prompt, name or
    /// quote can reach this table: `DownstreamRunMetric` has only a job id, a
    /// backend, timings, token counts, a fixed error-class token, a thermal
    /// state token and a timestamp.
    func writeMetric(_ metric: DownstreamRunMetric) throws {
        try execute(
            """
            INSERT INTO run_metric (job_id, backend, elapsed_ms, input_tokens, output_tokens, error_class, thermal_state, completed_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """,
            failure: "The downstream run metric could not be written"
        ) { statement in
            Self.bindInt64(statement, 1, metric.jobID)
                && Self.bindText(statement, 2, metric.backend.rawValue)
                && Self.bindInt(statement, 3, metric.elapsedMilliseconds)
                && Self.bindOptionalInt(statement, 4, metric.inputTokens)
                && Self.bindOptionalInt(statement, 5, metric.outputTokens)
                && Self.bindOptionalText(statement, 6, metric.errorClass)
                && Self.bindOptionalText(statement, 7, metric.thermalState)
                && Self.bindDate(statement, 8, metric.completedAt)
        }
    }

    /// Stamps the backend that produced a job's outcome onto the job row, for
    /// the diagnostics screen. Nothing here depends on the model having
    /// succeeded: the engine is recorded even for a failed attempt.
    func recordBackend(_ backend: DownstreamBackend, jobID: Int64) throws {
        try execute(
            "UPDATE job SET backend = ? WHERE id = ?;",
            failure: "The downstream job backend could not be recorded"
        ) { statement in
            Self.bindText(statement, 1, backend.rawValue) && Self.bindInt64(statement, 2, jobID)
        }
    }

    private struct ClaimCandidate {
        let jobID: Int64
        let sourceID: String
        let generation: Int
        let attempt: Int
        let lo: Int
        let hi: Int
        let meetingID: UUID
        let captureInstant: Date?
        let captureZoneIdentifier: String?
        let importedAt: Date
    }

    private func nextClaimCandidate(now: Int64, stage: DownstreamJobStage) throws -> ClaimCandidate? {
        var statement: OpaquePointer?
        let sql = """
            SELECT j.id, j.r, j.rev, j.attempt, j.lo, j.hi,
                   r.meeting_id, r.capture_instant, r.capture_zone, r.imported_at
            FROM job j
            JOIN rec r ON r.id = j.r AND r.rev = j.rev
            WHERE (j.state = 'queued' OR (j.state = 'running' AND j.until <= ?))
              AND j.stage = ?
              AND (j.retry_after = 0 OR j.retry_after <= ?)
            ORDER BY j.r ASC, j.lo ASC
            LIMIT 1;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The next downstream job could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindInt64(statement, 1, now),
              Self.bindText(statement, 2, stage.rawValue),
              Self.bindInt64(statement, 3, now) else {
            throw DownstreamLedgerError(
                message: "The next downstream job query could not be bound: \(Self.errorMessage(database))"
            )
        }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            if step == SQLITE_DONE { return nil }
            throw DownstreamLedgerError(
                message: "The next downstream job could not be read: \(Self.errorMessage(database))"
            )
        }
        guard let meetingID = UUID(uuidString: Self.textColumn(statement, 6)) else {
            throw DownstreamLedgerError(message: "The downstream source has an invalid meeting ID.")
        }
        return ClaimCandidate(
            jobID: sqlite3_column_int64(statement, 0),
            sourceID: Self.textColumn(statement, 1),
            generation: Int(sqlite3_column_int64(statement, 2)),
            attempt: Int(sqlite3_column_int64(statement, 3)),
            lo: Int(sqlite3_column_int64(statement, 4)),
            hi: Int(sqlite3_column_int64(statement, 5)),
            meetingID: meetingID,
            captureInstant: Self.optionalDateColumn(statement, 7),
            captureZoneIdentifier: Self.optionalTextColumn(statement, 8),
            importedAt: Self.dateColumn(statement, 9)
        )
    }

    private func ownsLocked(_ lease: DownstreamLease, now: Int64) throws -> Bool {
        guard lease.core.generation == lease.source.generation,
              lease.core.meetingID == lease.source.meetingID else {
            return false
        }
        var statement: OpaquePointer?
        let sql = """
            SELECT 1
            FROM job j
            JOIN rec r ON r.id = j.r AND r.rev = j.rev
            WHERE j.id = ?
              AND j.attempt = ?
              AND j.state = 'running'
              AND j.until > ?
              AND j.lease_token = ?
              AND j.lease_owner = ?
              AND j.stage = ?
              AND j.r = ?
              AND j.rev = ?
              AND j.lo = ?
              AND j.hi = ?
              AND r.meeting_id = ?
            LIMIT 1;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream lease could not be checked: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindInt64(statement, 1, lease.jobID),
              Self.bindInt(statement, 2, lease.attempt),
              Self.bindInt64(statement, 3, now),
              Self.bindText(statement, 4, lease.token),
              Self.bindText(statement, 5, processToken),
              Self.bindText(statement, 6, lease.stage.rawValue),
              Self.bindText(statement, 7, lease.source.sourceID),
              Self.bindInt(statement, 8, lease.source.generation),
              Self.bindInt(statement, 9, lease.core.lo),
              Self.bindInt(statement, 10, lease.core.hi),
              Self.bindText(statement, 11, lease.source.meetingID.uuidString) else {
            throw DownstreamLedgerError(
                message: "The downstream lease query could not be bound: \(Self.errorMessage(database))"
            )
        }
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw DownstreamLedgerError(
                message: "The downstream lease could not be checked: \(Self.errorMessage(database))"
            )
        }
    }

    private func insertObservations(_ observations: [DownstreamObservation], jobID: Int64) throws {
        guard !observations.isEmpty else { return }
        var statement: OpaquePointer?
        let sql = """
            INSERT OR IGNORE INTO obs
                (j, n, k, kind, prior, run_id, clause, effective_at, learned_at,
                 segment_id, segment_revision, speaker_ordinal, start_seconds, end_seconds)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream observation insert could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        for observation in observations {
            let segment = observation.triggerSegment
            guard Self.bindInt64(statement, 1, jobID),
                  Self.bindInt(statement, 2, segment.index),
                  Self.bindText(statement, 3, observation.trackKey),
                  Self.bindText(statement, 4, observation.kind.rawValue),
                  Self.bindOptionalInt(statement, 5, observation.priorIndex),
                  Self.bindInt64(statement, 6, observation.runID),
                  Self.bindOptionalText(statement, 7, observation.clause),
                  Self.bindOptionalDate(statement, 8, observation.effectiveAt),
                  Self.bindDate(statement, 9, observation.learnedAt),
                  Self.bindOptionalText(statement, 10, segment.segmentID),
                  Self.bindInt(statement, 11, segment.revision),
                  Self.bindOptionalInt(statement, 12, segment.speakerOrdinal),
                  Self.bindOptionalDouble(statement, 13, segment.startSeconds),
                  Self.bindOptionalDouble(statement, 14, segment.endSeconds) else {
                throw DownstreamLedgerError(
                    message: "A downstream observation could not be bound: \(Self.errorMessage(database))"
                )
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DownstreamLedgerError(
                    message: "A downstream observation could not be written: \(Self.errorMessage(database))"
                )
            }
            sqlite3_reset(statement)
        }
    }

    // MARK: - Coverage, events and lifecycle

    /// Completed weight versus total job weight for one source. Superseded
    /// parents are excluded from total so disjoint children are not counted
    /// twice; review gaps and blocked ranges remain part of total.
    /// Completed versus total indexed segment weight for one source and one
    /// stage, plus the per-state pendings the UI surfaces. Defaults to the
    /// `.locate` stage so existing callers keep reading change-scan progress;
    /// the `.highlight` sweep is counted through the same method with its own
    /// stage. `done` includes `empty` ranges (scanned, nothing found).
    func coverage(sourceID: String, stage: DownstreamJobStage = .locate) -> DownstreamCoverage {
        var statement: OpaquePointer?
        let sql = """
            SELECT COALESCE(SUM(CASE WHEN state IN ('done', 'empty') THEN hi - lo + 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN state <> 'superseded' THEN hi - lo + 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN state = 'queued' THEN hi - lo + 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN state = 'running' THEN hi - lo + 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN state = 'blocked' THEN hi - lo + 1 ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN state = 'review' THEN hi - lo + 1 ELSE 0 END), 0)
            FROM job
            WHERE r = ? AND stage = ?;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement,
              Self.bindText(statement, 1, sourceID),
              Self.bindText(statement, 2, stage.rawValue) else {
            sqlite3_finalize(statement)
            return DownstreamCoverage(done: 0, total: 0)
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            return DownstreamCoverage(done: 0, total: 0)
        }
        return DownstreamCoverage(
            done: Int(sqlite3_column_int64(statement, 0)),
            total: Int(sqlite3_column_int64(statement, 1)),
            queued: Int(sqlite3_column_int64(statement, 2)),
            running: Int(sqlite3_column_int64(statement, 3)),
            blocked: Int(sqlite3_column_int64(statement, 4)),
            review: Int(sqlite3_column_int64(statement, 5))
        )
    }

    /// Observation events from done jobs in source order (turn tick, then
    /// segment index, then insertion order), ready for
    /// `DownstreamStateReducer.apply`. Observations of running, queued,
    /// superseded or review ranges are never visible.
    func events(sourceID: String) -> [(trackKey: String, kind: DownstreamChangeKind)] {
        (try? eventsQuery(sourceID: sourceID)) ?? []
    }

    /// Verified observations with their exact transcript text and provenance,
    /// in source order, for the writeback layer. Empty on any read failure.
    func observations(sourceID: String) -> [DownstreamStoredObservation] {
        (try? observationsQuery(sourceID: sourceID)) ?? []
    }

    private func observationsQuery(sourceID: String) throws -> [DownstreamStoredObservation] {
        var statement: OpaquePointer?
        let sql = """
            SELECT o.k, o.kind, t.n, o.segment_id, o.speaker_ordinal, t.words, o.prior
            FROM obs o
            JOIN job j ON j.id = o.j
            JOIN turn t ON t.r = j.r AND t.n = o.n
            WHERE j.r = ? AND j.state IN ('done', 'empty')
            ORDER BY t.t ASC, t.n ASC, o.rowid ASC;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream observations could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, sourceID) else {
            throw DownstreamLedgerError(
                message: "The downstream observations query could not be bound: \(Self.errorMessage(database))"
            )
        }
        var rows: [DownstreamStoredObservation] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let kind = DownstreamChangeKind(rawValue: Self.textColumn(statement, 1)) {
                rows.append(DownstreamStoredObservation(
                    trackKey: Self.textColumn(statement, 0),
                    kind: kind,
                    index: Int(sqlite3_column_int64(statement, 2)),
                    segmentID: Self.textColumn(statement, 3),
                    speakerOrdinal: Self.optionalIntColumn(statement, 4),
                    text: Self.textColumn(statement, 5),
                    priorIndex: Self.optionalIntColumn(statement, 6)
                ))
            }
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream observations could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    // MARK: Occurrences and relations (deterministic reconciliation)

    /// Upserts one reconciled occurrence. Identity is the deterministic id the
    /// reconciler derives from the occurrence key, so re-running a scan updates
    /// the same row instead of duplicating it.
    func upsertOccurrence(_ occurrence: DownstreamOccurrence) throws {
        try execute(
            """
            INSERT INTO occurrence (id, project, subject, state, confirmed_owner)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                project = excluded.project, subject = excluded.subject,
                state = excluded.state, confirmed_owner = excluded.confirmed_owner;
            """,
            failure: "The downstream occurrence could not be stored"
        ) { statement in
            Self.bindText(statement, 1, occurrence.id.uuidString)
                && Self.bindOptionalText(statement, 2, occurrence.project)
                && Self.bindText(statement, 3, occurrence.subject)
                && Self.bindText(statement, 4, occurrence.state.rawValue)
                && Self.bindOptionalText(statement, 5, occurrence.confirmedOwner)
        }
    }

    /// Upserts one supported relation edge between two occurrences. Support is
    /// serialized as JSON text under the (from, to, kind) key.
    func linkRelation(_ relation: DownstreamRelation) throws {
        let supportJSON = (try? JSONEncoder().encode(relation.support))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        try execute(
            """
            INSERT INTO relation (from_id, to_id, kind, support, confirmed)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(from_id, to_id, kind) DO UPDATE SET
                support = excluded.support, confirmed = excluded.confirmed;
            """,
            failure: "The downstream relation could not be stored"
        ) { statement in
            Self.bindText(statement, 1, relation.from.uuidString)
                && Self.bindText(statement, 2, relation.to.uuidString)
                && Self.bindText(statement, 3, relation.kind.rawValue)
                && Self.bindText(statement, 4, supportJSON)
                && Self.bindInt(statement, 5, relation.confirmed ? 1 : 0)
        }
    }

    /// Every reconciled occurrence across all sources, for Ask and the mind map.
    func occurrences() -> [DownstreamOccurrence] {
        (try? occurrencesQuery()) ?? []
    }

    private func occurrencesQuery() throws -> [DownstreamOccurrence] {
        var statement: OpaquePointer?
        let sql = "SELECT id, project, subject, state, confirmed_owner FROM occurrence ORDER BY subject, id;"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream occurrences could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        var rows: [DownstreamOccurrence] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let id = UUID(uuidString: Self.textColumn(statement, 0)),
               let state = DownstreamOccurrenceState(rawValue: Self.textColumn(statement, 3)) {
                rows.append(DownstreamOccurrence(
                    id: id,
                    project: Self.optionalTextColumn(statement, 1),
                    subject: Self.textColumn(statement, 2),
                    state: state,
                    confirmedOwner: Self.optionalTextColumn(statement, 4)
                ))
            }
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream occurrences could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    /// Every relation edge, for the mind map.
    func relations() -> [DownstreamRelation] {
        (try? relationsQuery()) ?? []
    }

    private func relationsQuery() throws -> [DownstreamRelation] {
        var statement: OpaquePointer?
        let sql = "SELECT from_id, to_id, kind, support, confirmed FROM relation ORDER BY from_id, to_id, kind;"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream relations could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        var rows: [DownstreamRelation] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let from = UUID(uuidString: Self.textColumn(statement, 0)),
               let to = UUID(uuidString: Self.textColumn(statement, 1)),
               let kind = DownstreamRelationKind(rawValue: Self.textColumn(statement, 2)) {
                let support: [DownstreamSupport] = (try? JSONDecoder().decode(
                    [DownstreamSupport].self, from: Data(Self.textColumn(statement, 3).utf8)
                )) ?? []
                rows.append(DownstreamRelation(
                    from: from, to: to, kind: kind, support: support,
                    confirmed: Int(sqlite3_column_int64(statement, 4)) != 0
                ))
            }
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream relations could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    private func eventsQuery(sourceID: String) throws -> [(trackKey: String, kind: DownstreamChangeKind)] {
        var statement: OpaquePointer?
        let sql = """
            SELECT o.k, o.kind
            FROM obs o
            JOIN job j ON j.id = o.j
            JOIN turn t ON t.r = j.r AND t.n = o.n
            WHERE j.r = ? AND j.state IN ('done', 'empty')
            ORDER BY t.t ASC, t.n ASC, o.rowid ASC;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream timeline could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, sourceID) else {
            throw DownstreamLedgerError(
                message: "The downstream timeline query could not be bound: \(Self.errorMessage(database))"
            )
        }
        var rows: [(trackKey: String, kind: DownstreamChangeKind)] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let rawKind = Self.optionalTextColumn(statement, 1),
               let kind = DownstreamChangeKind(rawValue: rawKind) {
                rows.append((trackKey: Self.textColumn(statement, 0), kind: kind))
            }
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream timeline could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    /// Returns expired leases and leases stamped by an earlier open/process
    /// to `queued`, clearing token/owner/expiry while keeping the attempt
    /// counter monotonic so any old lease stays invalid. Never throws; a
    /// failed reclaim rolls back and leaves the rows for the next attempt.
    func reclaimDeadLeases(now: Int64) {
        do {
            try Self.exec(database, "BEGIN IMMEDIATE;")
            var transactionOpen = true
            defer {
                if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
            }
            try execute(
                """
                UPDATE job
                SET state = 'queued', lease_token = NULL, lease_owner = NULL, until = 0
                WHERE state = 'running'
                  AND (until <= ? OR lease_owner IS NULL OR lease_owner <> ?);
                """,
                failure: "Expired downstream leases could not be reclaimed"
            ) { statement in
                Self.bindInt64(statement, 1, now) && Self.bindText(statement, 2, self.processToken)
            }
            try Self.exec(database, "COMMIT;")
            transactionOpen = false
        } catch {
            // Reclaim is best-effort; the transaction defer above rolled back.
        }
    }

    /// Erases one source's search rows and its `rec` row; turns, jobs, leases
    /// and observations cascade with the source, and run_metric rows follow
    /// their jobs. Occurrence/relation/review are not source-keyed here.
    func forget(sourceID: String) throws {
        try Self.exec(database, "BEGIN IMMEDIATE;")
        var transactionOpen = true
        defer {
            if transactionOpen { _ = try? Self.exec(database, "ROLLBACK;") }
        }
        if supportsFTS {
            try deleteSearchRows(sourceID: sourceID)
        }
        try execute(
            "DELETE FROM rec WHERE id = ?;",
            failure: "The downstream source could not be forgotten"
        ) { statement in
            Self.bindText(statement, 1, sourceID)
        }
        try Self.exec(database, "COMMIT;")
        transactionOpen = false
    }

    // MARK: - Search

    /// Full-text search over the indexed turns. With FTS5 the phrase is
    /// wrapped as one quoted FTS string (embedded double quotes doubled), so
    /// FTS operators in user input stay literal. Without FTS5, or if the FTS
    /// query itself cannot run, a LIKE substring fallback with `%`, `_` and
    /// `\` escaped is used. Returns matched refs in source order.
    func search(_ phrase: String) -> [DownstreamSegmentRef] {
        let query = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        if supportsFTS, let hits = try? searchFTS(query) {
            return hits
        }
        return (try? searchLike(query)) ?? []
    }

    private func searchFTS(_ phrase: String) throws -> [DownstreamSegmentRef] {
        let escaped = phrase.replacingOccurrences(of: "\"", with: "\"\"")
        let match = "\"\(escaped)\""
        var statement: OpaquePointer?
        let sql = """
            SELECT t.segment_id, t.n, t.seg_revision, t.speaker_ordinal, t.start_seconds, t.end_seconds
            FROM search
            JOIN turn t ON t.r = search.r AND t.n = search.n
            WHERE search MATCH ?
            ORDER BY t.r ASC, t.t ASC, t.n ASC;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream search could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, match) else {
            throw DownstreamLedgerError(
                message: "The downstream search query could not be bound: \(Self.errorMessage(database))"
            )
        }
        var rows: [DownstreamSegmentRef] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append(Self.readSegment(statement))
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream search could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    private func searchLike(_ phrase: String) throws -> [DownstreamSegmentRef] {
        let escaped = phrase
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"
        var statement: OpaquePointer?
        let sql = """
            SELECT t.segment_id, t.n, t.seg_revision, t.speaker_ordinal, t.start_seconds, t.end_seconds
            FROM turn t
            WHERE t.words LIKE ? ESCAPE '\\'
            ORDER BY t.r ASC, t.t ASC, t.n ASC;
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(
                message: "The downstream fallback search could not be prepared: \(Self.errorMessage(database))"
            )
        }
        defer { sqlite3_finalize(statement) }
        guard Self.bindText(statement, 1, pattern) else {
            throw DownstreamLedgerError(
                message: "The downstream fallback search could not be bound: \(Self.errorMessage(database))"
            )
        }
        var rows: [DownstreamSegmentRef] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append(Self.readSegment(statement))
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw DownstreamLedgerError(
                message: "The downstream fallback search could not be read: \(Self.errorMessage(database))"
            )
        }
        return rows
    }

    private func deleteSearchRows(sourceID: String) throws {
        try execute(
            "DELETE FROM search WHERE r = ?;",
            failure: "The downstream search rows could not be cleared"
        ) { statement in
            Self.bindText(statement, 1, sourceID)
        }
    }

    // MARK: - SQLite helpers

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func exec(_ database: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw DownstreamLedgerError(
                message: "The downstream ledger statement failed: \(errorMessage(database))"
            )
        }
    }

    private func execute(
        _ sql: String,
        failure: String,
        _ bind: (OpaquePointer) -> Bool = { _ in true }
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DownstreamLedgerError(message: "\(failure): \(Self.errorMessage(database))")
        }
        defer { sqlite3_finalize(statement) }
        guard bind(statement) else {
            throw DownstreamLedgerError(message: "\(failure): \(Self.errorMessage(database))")
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DownstreamLedgerError(message: "\(failure): \(Self.errorMessage(database))")
        }
    }

    private static func errorMessage(_ database: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(database))
    }

    @discardableResult
    private static func bindText(_ statement: OpaquePointer, _ index: Int32, _ value: String) -> Bool {
        sqlite3_bind_text(statement, index, value, -1, sqliteTransient) == SQLITE_OK
    }

    @discardableResult
    private static func bindOptionalText(_ statement: OpaquePointer, _ index: Int32, _ value: String?) -> Bool {
        if let value { return bindText(statement, index, value) }
        return sqlite3_bind_null(statement, index) == SQLITE_OK
    }

    @discardableResult
    private static func bindInt(_ statement: OpaquePointer, _ index: Int32, _ value: Int) -> Bool {
        sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK
    }

    @discardableResult
    private static func bindInt64(_ statement: OpaquePointer, _ index: Int32, _ value: Int64) -> Bool {
        sqlite3_bind_int64(statement, index, value) == SQLITE_OK
    }

    @discardableResult
    private static func bindOptionalInt(_ statement: OpaquePointer, _ index: Int32, _ value: Int?) -> Bool {
        if let value { return bindInt(statement, index, value) }
        return sqlite3_bind_null(statement, index) == SQLITE_OK
    }

    @discardableResult
    private static func bindDouble(_ statement: OpaquePointer, _ index: Int32, _ value: Double) -> Bool {
        sqlite3_bind_double(statement, index, value) == SQLITE_OK
    }

    @discardableResult
    private static func bindOptionalDouble(_ statement: OpaquePointer, _ index: Int32, _ value: Double?) -> Bool {
        if let value { return bindDouble(statement, index, value) }
        return sqlite3_bind_null(statement, index) == SQLITE_OK
    }

    @discardableResult
    private static func bindDate(_ statement: OpaquePointer, _ index: Int32, _ value: Date) -> Bool {
        bindDouble(statement, index, value.timeIntervalSince1970)
    }

    @discardableResult
    private static func bindOptionalDate(_ statement: OpaquePointer, _ index: Int32, _ value: Date?) -> Bool {
        if let value { return bindDate(statement, index, value) }
        return sqlite3_bind_null(statement, index) == SQLITE_OK
    }

    private static func textColumn(_ statement: OpaquePointer, _ index: Int32) -> String {
        optionalTextColumn(statement, index) ?? ""
    }

    private static func optionalTextColumn(_ statement: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: text)
    }

    private static func optionalIntColumn(_ statement: OpaquePointer, _ index: Int32) -> Int? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(statement, index))
    }

    private static func optionalDoubleColumn(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, index)
    }

    private static func dateColumn(_ statement: OpaquePointer, _ index: Int32) -> Date {
        Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
    }

    private static func optionalDateColumn(_ statement: OpaquePointer, _ index: Int32) -> Date? {
        guard let seconds = optionalDoubleColumn(statement, index) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func readSegment(_ statement: OpaquePointer) -> DownstreamSegmentRef {
        DownstreamSegmentRef(
            segmentID: textColumn(statement, 0),
            index: Int(sqlite3_column_int64(statement, 1)),
            revision: Int(sqlite3_column_int64(statement, 2)),
            speakerOrdinal: optionalIntColumn(statement, 3),
            startSeconds: optionalDoubleColumn(statement, 4),
            endSeconds: optionalDoubleColumn(statement, 5)
        )
    }
}
