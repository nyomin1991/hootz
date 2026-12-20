import Foundation

// Standalone regression harness for DownstreamLedger.swift — the SQLite
// transactional store behind the downstream orchestrator. It ports the 12
// replay.py reference cases against the Swift contract in
// DownstreamModels.swift:
//   1. search_without_ai   2. repeated_result   3. invalid_ref_rolls_back
//   4. outside_core        5. crash_reopen      6. empty_success
//   7. delete_inflight     8. edit              9. proposal_and_hold
//  10. late_arrival       11. lease_expired    12. recurrence
//
// Compile on a Mac (macOS, Foundation + SQLite3 only):
//   xcrun swiftc -parse-as-library prototype/DownstreamModels.swift \
//     prototype/DownstreamLedger.swift prototype/check-downstream-ledger.swift \
//     -lsqlite3 -o /tmp/chk-downstream-ledger
//   /tmp/chk-downstream-ledger

@main
struct CheckDownstreamLedger {
    static func main() async throws {
        var checks = 0
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            if !condition() { failures.append(message) }
        }

        // Sample turns shared by the replay.py cases: Atlas deck, Legal, launch
        // in April. Each turn becomes a DownstreamLine: a stable provenance ref
        // (segmentID, index, revision) plus the exact transcript text the ledger
        // indexes for search.
        let sampleTurns = [
            "I'll send the Atlas deck by Friday.",
            "Legal needs to review it first.",
            "We'll launch in April."
        ]
        let editedTurns = [
            "I'll send the roadmap by Friday.",
            "Legal needs to review it first.",
            "We'll launch in May."
        ]

        func tempDatabaseURL() -> URL {
            FileManager.default.temporaryDirectory
                .appendingPathComponent("hootz-downstream-ledger-\(UUID().uuidString).sqlite3")
        }
        var temporaryURLs: [URL] = []
        func openLedger(reset: Bool = false) throws -> DownstreamLedger {
            let url = tempDatabaseURL()
            temporaryURLs.append(url)
            return try DownstreamLedger.open(at: url, reset: reset)
        }
        func cleanUpTemporaryDatabases() {
            let manager = FileManager.default
            for url in temporaryURLs {
                for path in [url.path, url.path + "-wal", url.path + "-shm", url.path + "-journal"] {
                    try? manager.removeItem(atPath: path)
                }
            }
        }
        func makeSource(
            _ id: String,
            generation: Int = 1,
            meetingID: UUID = UUID()
        ) -> DownstreamSourceIdentity {
            DownstreamSourceIdentity(
                meetingID: meetingID,
                sourceID: id,
                generation: generation,
                captureInstant: Date(timeIntervalSince1970: 1_700_000_000),
                captureZoneIdentifier: "UTC",
                importedAt: Date(timeIntervalSince1970: 1_700_000_100)
            )
        }
        func makeLines(
            _ turns: [String] = sampleTurns,
            generation: Int = 1
        ) -> [DownstreamLine] {
            turns.enumerated().map { index, text in
                DownstreamLine(
                    ref: DownstreamSegmentRef(
                        segmentID: "seg\(index)",
                        index: index,
                        revision: generation,
                        speakerOrdinal: index + 1,
                        startSeconds: Double(index * 5),
                        endSeconds: Double(index * 5 + 4)
                    ),
                    text: text
                )
            }
        }
        func observation(
            _ segment: DownstreamSegmentRef,
            _ kind: DownstreamChangeKind,
            key: String,
            prior: Int? = nil,
            runID: Int64 = 1
        ) -> DownstreamObservation {
            DownstreamObservation(
                runID: runID,
                triggerSegment: segment,
                priorIndex: prior,
                kind: kind,
                trackKey: key,
                clause: nil,
                effectiveAt: nil,
                learnedAt: Date(timeIntervalSince1970: 1_700_000_200)
            )
        }
        func reducedView(
            _ events: [(trackKey: String, kind: DownstreamChangeKind)]
        ) -> [String: DownstreamOccurrenceState] {
            DownstreamStateReducer.apply(events)
        }

        // MARK: 1. search_without_ai

        do {
            let ledger = try openLedger()
            let source = makeSource("search-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 1)

            let hits = await ledger.search("Atlas")
            expect(hits.count == 1, "search_without_ai: one hit for 'Atlas'")
            expect(hits.first?.index == 0 && hits.first?.segmentID == "seg0",
                   "search_without_ai: the hit returns the indexed segment ref")
            let coverage = await ledger.coverage(sourceID: source.sourceID)
            expect(coverage == DownstreamCoverage(done: 0, total: 3),
                   "search_without_ai: coverage is (0,3) before any model work")
        }

        // MARK: 2. repeated_result

        do {
            let ledger = try openLedger()
            let source = makeSource("repeat-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 3)

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "repeated_result: claim returns a lease")
            if let lease = claimed {
                let commitment = observation(lines[0].ref, .commitment, key: "deck")
                let proposal = observation(lines[1].ref, .proposal, key: "legal")
                let first = try await ledger.publish(
                    lease,
                    observations: [commitment, commitment, proposal],
                    now: 1
                )
                expect(first, "repeated_result: the first publish succeeds")
                let afterFirst = await ledger.events(sourceID: source.sourceID)
                expect(afterFirst.count == 2,
                       "repeated_result: duplicate observations collapse to 2 timeline rows")

                let repeated = try await ledger.publish(
                    lease,
                    observations: [commitment, proposal],
                    now: 2
                )
                expect(!repeated, "repeated_result: republishing a finished lease returns false")
                let afterReplay = await ledger.events(sourceID: source.sourceID)
                expect(afterReplay.count == 2,
                       "repeated_result: the replay leaves the 2 timeline rows unchanged")
            }
        }

        // MARK: 3. invalid_ref_rolls_back

        do {
            let ledger = try openLedger()
            let source = makeSource("invalid-prior-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 3)

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "invalid_ref_rolls_back: claim returns a lease")
            if let lease = claimed {
                let valid = observation(lines[0].ref, .commitment, key: "deck")
                let badPrior = observation(lines[2].ref, .commitment, key: "legal", prior: 3)
                var threw = false
                do {
                    _ = try await ledger.publish(
                        lease, observations: [valid, badPrior], now: 1
                    )
                } catch {
                    threw = true
                }
                expect(threw, "invalid_ref_rolls_back: a bad prior index throws")
                let events = await ledger.events(sourceID: source.sourceID)
                expect(events.isEmpty,
                       "invalid_ref_rolls_back: rollback writes nothing from the batch")
                let coverage = await ledger.coverage(sourceID: source.sourceID)
                expect(coverage == DownstreamCoverage(done: 0, total: 3),
                       "invalid_ref_rolls_back: coverage stays (0,3) after rollback")
                let owns = await ledger.stillOwns(lease, now: 2)
                expect(owns, "invalid_ref_rolls_back: the lease is still live after rollback")
            }
        }

        // MARK: 4. outside_core

        do {
            let ledger = try openLedger()
            let source = makeSource("outside-core-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 2)

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "outside_core: claim returns a lease")
            if let lease = claimed {
                let outside = observation(lines[2].ref, .request, key: "legal")
                var threw = false
                do {
                    _ = try await ledger.publish(lease, observations: [outside], now: 1)
                } catch {
                    threw = true
                }
                expect(threw, "outside_core: a trigger outside lo...hi throws")
                let events = await ledger.events(sourceID: source.sourceID)
                expect(events.isEmpty, "outside_core: the rejected observation is not stored")
                let coverage = await ledger.coverage(sourceID: source.sourceID)
                expect(coverage == DownstreamCoverage(done: 0, total: 3),
                       "outside_core: coverage is unchanged at (0,3)")
            }
        }

        // MARK: 5. crash_reopen

        do {
            let url = tempDatabaseURL()
            temporaryURLs.append(url)
            let first = try DownstreamLedger.open(at: url)
            let source = makeSource("crash-source")
            let lines = makeLines()
            try await first.ingest(source, lines: lines, width: 1)

            let claimed = await first.claim(now: 0, stage: .locate)
            expect(claimed != nil, "crash_reopen: initial claim returns a lease")
            if let oldLease = claimed {
                // Inject a failure on the first process: index 2 is outside
                // the width-1 core 0...0, so publish throws and rolls back.
                let invalid = observation(lines[2].ref, .hold, key: "deck")
                var failed = false
                do {
                    _ = try await first.publish(oldLease, observations: [invalid], now: 1)
                } catch {
                    failed = true
                }
                expect(failed, "crash_reopen: the injected publish failure throws")

                let reopened = try DownstreamLedger.open(at: url)
                let reopenedCoverage = await reopened.coverage(sourceID: source.sourceID)
                expect(reopenedCoverage == DownstreamCoverage(done: 0, total: 3),
                       "crash_reopen: reopened coverage is unchanged at (0,3)")

                let valid = observation(lines[0].ref, .commitment, key: "deck")
                let stalePublished = try await reopened.publish(
                    oldLease, observations: [valid], now: 32
                )
                expect(!stalePublished,
                       "crash_reopen: the old lease cannot publish at now=32 after reopen")
                let staleOwns = await reopened.stillOwns(oldLease, now: 32)
                expect(!staleOwns, "crash_reopen: the old lease is no longer owned")
                let staleEvents = await reopened.events(sourceID: source.sourceID)
                expect(staleEvents.isEmpty, "crash_reopen: the stale publish wrote nothing")

                let fresh = await reopened.claim(now: 31, stage: .locate)
                expect(fresh != nil, "crash_reopen: a fresh claim at now=31 succeeds")
                expect(fresh?.jobID == oldLease.jobID,
                       "crash_reopen: the fresh claim resumes the same job row")
                expect(fresh?.attempt == oldLease.attempt + 1,
                       "crash_reopen: the fresh claim bumps the attempt counter")
            }
        }

        // MARK: 6. empty_success

        do {
            let ledger = try openLedger()
            let source = makeSource("empty-success-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 2)

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "empty_success: claim returns a lease")
            if let lease = claimed {
                expect(lease.core.lo == 0 && lease.core.hi == 1,
                       "empty_success: width 2 over 3 turns leases core 0...1")
                let published = try await ledger.publish(lease, observations: [], now: 1)
                expect(published, "empty_success: an empty valid result still publishes")
                let coverage = await ledger.coverage(sourceID: source.sourceID)
                expect(coverage == DownstreamCoverage(done: 2, total: 3),
                       "empty_success: coverage is (2,3) after the empty range is done")
                let events = await ledger.events(sourceID: source.sourceID)
                expect(events.isEmpty, "empty_success: empty success adds no timeline rows")
            }

            let tail = await ledger.claim(now: 2, stage: .locate)
            expect(tail != nil, "empty_success: the tail job is claimable")
            expect(tail?.core.lo == 2 && tail?.core.hi == 2,
                   "empty_success: the width-2 tail job covers 2...2")
            if let tail {
                let published = try await ledger.publish(tail, observations: [], now: 3)
                expect(published, "empty_success: the tail empty result publishes")
                let coverage = await ledger.coverage(sourceID: source.sourceID)
                expect(coverage == DownstreamCoverage(done: 3, total: 3),
                       "empty_success: coverage reaches (3,3)")
            }
        }

        // MARK: 7. delete_inflight

        do {
            let ledger = try openLedger()
            let source = makeSource("delete-inflight-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 3)

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "delete_inflight: claim returns a lease")
            if let lease = claimed {
                let valid = observation(lines[0].ref, .commitment, key: "deck")
                try await ledger.forget(sourceID: source.sourceID)
                let published = try await ledger.publish(
                    lease, observations: [valid], now: 1
                )
                expect(!published,
                       "delete_inflight: publish after forget returns false")
                let events = await ledger.events(sourceID: source.sourceID)
                expect(events.isEmpty, "delete_inflight: no timeline rows survive forget")
                let coverage = await ledger.coverage(sourceID: source.sourceID)
                expect(coverage == DownstreamCoverage(done: 0, total: 0),
                       "delete_inflight: coverage is (0,0) after forget")
                let hits = await ledger.search("Atlas")
                expect(hits.isEmpty, "delete_inflight: search no longer finds the source")
                let segmentsAfter = try await ledger.segments(
                    sourceID: source.sourceID, generation: 1
                )
                expect(segmentsAfter.isEmpty,
                       "delete_inflight: segments no longer exist after forget")
            }
        }

        // MARK: 8. edit

        do {
            let ledger = try openLedger()
            let meetingID = UUID()
            let firstSource = makeSource("edit-source", generation: 1, meetingID: meetingID)
            let firstLines = makeLines(sampleTurns, generation: 1)
            try await ledger.ingest(firstSource, lines: firstLines, width: 3)

            let beforeHits = await ledger.search("Atlas")
            expect(beforeHits.count == 1, "edit: the old revision indexes 'Atlas'")

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "edit: claim returns a lease")
            if let oldLease = claimed {
                let secondSource = makeSource("edit-source", generation: 2, meetingID: meetingID)
                let secondLines = makeLines(editedTurns, generation: 2)
                try await ledger.ingest(secondSource, lines: secondLines, width: 3)

                let oldObservation = observation(firstLines[0].ref, .commitment, key: "deck")
                let oldPublished = try await ledger.publish(
                    oldLease, observations: [oldObservation], now: 1
                )
                expect(!oldPublished,
                       "edit: the old-generation lease cannot publish after re-ingest")
                let events = await ledger.events(sourceID: firstSource.sourceID)
                expect(events.isEmpty, "edit: the view is empty after the old publish is rejected")
                expect(reducedView(events).isEmpty,
                       "edit: the reducer sees no events for the edited source")

                let atlasHits = await ledger.search("Atlas")
                expect(atlasHits.isEmpty, "edit: search no longer finds the old phrase")
                let roadmapHits = await ledger.search("roadmap")
                expect(roadmapHits.count == 1 && roadmapHits.first?.index == 0,
                       "edit: search finds the new phrase in the new generation")

                let oldSegments = try await ledger.segments(
                    sourceID: firstSource.sourceID, generation: 1
                )
                expect(oldSegments.isEmpty, "edit: the old generation segments are erased")
                let newSegments = try await ledger.segments(
                    sourceID: firstSource.sourceID, generation: 2
                )
                expect(newSegments == secondLines.map(\.ref),
                       "edit: the new generation segments are stored exactly")
                let coverage = await ledger.coverage(sourceID: firstSource.sourceID)
                expect(coverage == DownstreamCoverage(done: 0, total: 3),
                       "edit: the new revision resets coverage to (0,3)")

                var staleRejected = false
                do {
                    try await ledger.ingest(secondSource, lines: secondLines, width: 3)
                } catch {
                    staleRejected = true
                }
                expect(staleRejected, "edit: an equal or older generation is rejected as stale")
            }
        }

        // MARK: 9. proposal_and_hold

        do {
            let ledger = try openLedger()
            let sourceA = makeSource("a-deck")
            let sourceB = makeSource("b-hold")
            let linesA = makeLines()
            let linesB = makeLines()
            try await ledger.ingest(sourceA, lines: linesA, width: 3)
            try await ledger.ingest(sourceB, lines: linesB, width: 3)

            let claimedA = await ledger.claim(now: 0, stage: .locate)
            expect(claimedA != nil, "proposal_and_hold: source A claim returns a lease")
            if let leaseA = claimedA {
                let publishedA = try await ledger.publish(
                    leaseA,
                    observations: [observation(linesA[0].ref, .commitment, key: "deck")],
                    now: 1
                )
                expect(publishedA, "proposal_and_hold: source A commitment publishes")
            }

            let claimedB = await ledger.claim(now: 1, stage: .locate)
            expect(claimedB != nil, "proposal_and_hold: source B claim returns a lease")
            if let leaseB = claimedB {
                let publishedB = try await ledger.publish(
                    leaseB,
                    observations: [
                        observation(linesB[1].ref, .hold, key: "deck"),
                        observation(linesB[2].ref, .commitment, key: "legal")
                    ],
                    now: 2
                )
                expect(publishedB, "proposal_and_hold: source B hold and commitment publish")

                let eventsA = await ledger.events(sourceID: sourceA.sourceID)
                let eventsB = await ledger.events(sourceID: sourceB.sourceID)
                let combined = reducedView(eventsA + eventsB)
                expect(combined["deck"] == .blocked && combined["legal"] == .open
                        && combined.count == 2,
                       "proposal_and_hold: two sources reconcile to deck blocked, legal open")

                try await ledger.forget(sourceID: sourceB.sourceID)
                let remainingA = await ledger.events(sourceID: sourceA.sourceID)
                let remainingB = await ledger.events(sourceID: sourceB.sourceID)
                let afterForget = reducedView(remainingA + remainingB)
                expect(afterForget["deck"] == .open && afterForget["legal"] == nil
                        && afterForget.count == 1,
                       "proposal_and_hold: forgetting the hold source leaves deck open")
            }
        }

        // MARK: 10. late_arrival

        do {
            let ledger = try openLedger()
            let earlySource = makeSource("a-early")
            let lateSource = makeSource("b-late")
            let lines = makeLines()
            try await ledger.ingest(earlySource, lines: lines, width: 3)

            let claimedEarly = await ledger.claim(now: 0, stage: .locate)
            expect(claimedEarly != nil, "late_arrival: early-source claim returns a lease")
            if let lease = claimedEarly {
                let published = try await ledger.publish(
                    lease,
                    observations: [observation(lines[0].ref, .commitment, key: "deck")],
                    now: 1
                )
                expect(published, "late_arrival: the early commitment publishes")
            }

            try await ledger.ingest(lateSource, lines: lines, width: 3)
            let claimedLate = await ledger.claim(now: 1, stage: .locate)
            expect(claimedLate != nil, "late_arrival: late-source claim returns a lease")
            if let lease = claimedLate {
                let published = try await ledger.publish(
                    lease,
                    observations: [observation(lines[0].ref, .request, key: "deck")],
                    now: 2
                )
                expect(published, "late_arrival: the late request publishes")

                let eventsEarly = await ledger.events(sourceID: earlySource.sourceID)
                let eventsLate = await ledger.events(sourceID: lateSource.sourceID)
                let chronological = reducedView(eventsEarly + eventsLate)
                expect(chronological["deck"] == .open,
                       "late_arrival: a later request keeps an already-open occurrence open")
                let lateArrivedFirst = reducedView(eventsLate + eventsEarly)
                expect(lateArrivedFirst["deck"] == .open,
                       "late_arrival: an earlier request followed by a commitment opens pending -> open")
                let lateOnly = reducedView(eventsLate)
                expect(lateOnly["deck"] == .pending,
                       "late_arrival: an unmatched request alone stays pending")
            }
        }

        // MARK: 11. lease_expired

        do {
            let ledger = try openLedger()
            let source = makeSource("lease-expired-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 3)

            let claimed = await ledger.claim(now: 10, stage: .locate)
            expect(claimed != nil, "lease_expired: claim returns a lease")
            if let lease = claimed {
                expect(lease.core.lo == 0 && lease.core.hi == 2,
                       "lease_expired: width 3 leases core 0...2")
                let valid = observation(lines[0].ref, .commitment, key: "deck")
                // Claimed at 10, expires at 40; publish at 40 is no longer owned.
                let published = try await ledger.publish(
                    lease, observations: [valid], now: 40
                )
                expect(!published, "lease_expired: publish at the expiry tick returns false")
                let events = await ledger.events(sourceID: source.sourceID)
                expect(events.isEmpty, "lease_expired: an expired publish writes no events")
                let owns = await ledger.stillOwns(lease, now: 40)
                expect(!owns, "lease_expired: stillOwns is false at the expiry tick")
                let coverage = await ledger.coverage(sourceID: source.sourceID)
                expect(coverage == DownstreamCoverage(done: 0, total: 3),
                       "lease_expired: coverage stays (0,3)")

                await ledger.reclaimDeadLeases(now: 40)
                let reclaimed = await ledger.claim(now: 41, stage: .locate)
                expect(reclaimed != nil, "lease_expired: the reclaimed job is claimable again")
                expect(reclaimed?.attempt == lease.attempt + 1,
                       "lease_expired: reclaiming and re-claiming bumps the attempt")
            }
        }

        // MARK: 12. recurrence

        do {
            let ledger = try openLedger()
            let source = makeSource("recurrence-source")
            let lines = makeLines()
            try await ledger.ingest(source, lines: lines, width: 3)

            let claimed = await ledger.claim(now: 0, stage: .locate)
            expect(claimed != nil, "recurrence: claim returns a lease")
            if let lease = claimed {
                let first = observation(lines[0].ref, .commitment, key: "deck")
                let repeated = observation(
                    lines[1].ref, .commitment, key: "deck-second-copy"
                )
                let published = try await ledger.publish(
                    lease, observations: [first, repeated], now: 1
                )
                expect(published, "recurrence: both commitment observations publish")
                let events = await ledger.events(sourceID: source.sourceID)
                expect(events.count == 2,
                       "recurrence: a repeated commitment under a second task key yields two occurrences")
                expect(Set(events.map { $0.trackKey }).count == 2,
                       "recurrence: the two tracked occurrences keep distinct task keys")
                let view = reducedView(events)
                expect(view["deck"] == .open && view["deck-second-copy"] == .open
                        && view.count == 2,
                       "recurrence: both occurrences are tracked as open")
            }
        }

        cleanUpTemporaryDatabases()
        for failure in failures { print("FAIL: \(failure)") }
        print("Downstream ledger checks: \(checks - failures.count)/\(checks) passed.")
        if failures.isEmpty {
            print("Ledger transactions, leases, search, and reconciliation replay cases are intact.")
            exit(0)
        }
        exit(1)
    }
}