//
//  LiveActivitySelfTest.swift
//  Hootz Live Activity prototype (SIMULATOR VERIFICATION ONLY)
//
//  Automated verification for the prototype host, mirroring the smoke-script
//  pattern the app already uses (launch arguments drive console-asserted
//  state). Never compiled into the integration build.
//
//  Modes:
//  * `--hootz-la-selftest`  — policy checks + the full ActivityKit lifecycle
//    through the manager (start after capture, dedupe, supersede, end,
//    intent routing through the shared dispatcher), then leaves one live
//    capture running and prints `LA-STEP live-capture-started` for the
//    script's process-death phase.
//  * `--hootz-la-reconcile` — relaunch mode: reconciles at startup (as the
//    launch wiring would) and polls until the orphaned card is gone.
//
//  Console lines the verify script asserts on:
//    LA-PASS / LA-FAIL <name> ...   individual steps
//    LA-SELFTEST: PASS <p>/<t>      summary (t includes failures)
//    LA-STEP live-capture-started   one card left running, app alive
//    LA-RECONCILE: found/clean/dirty
//

import ActivityKit
import Foundation
import UIKit

@MainActor
enum LiveActivitySelfTest {

    static func runIfNeeded(session: MockCaptureSession) async {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--hootz-la-selftest") {
            await runSelfTest(session: session)
        } else if arguments.contains("--hootz-la-reconcile") {
            await runReconcile(session: session)
        }
    }

    // MARK: Selftest

    private static func runSelfTest(session: MockCaptureSession) async {
        let manager = session.manager
        var passed = 0
        var failed = 0

        func expect(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                passed += 1
                log("LA-PASS \(name)")
            } else {
                failed += 1
                log("LA-FAIL \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            }
        }

        log("LA-ENV ios=\(UIDevice.current.systemVersion) activities=\(manager.authorizationEnabled) bundle=\(Bundle.main.bundleIdentifier ?? "?")")

        // Policy checks (RecordingActivityPolicy is ActivityKit-free, so the
        // same assertions run host-side in RecordingActivityLogicTests).
        expect("policy-clamp", {
            [0, -5, 1].allSatisfy { RecordingActivityPolicy.clampLimitMinutes($0) == 1 }
                && [60, 120].allSatisfy { RecordingActivityPolicy.clampLimitMinutes($0) == $0 }
                && RecordingActivityPolicy.clampLimitMinutes(121) == 120
        }())
        let started = Date(timeIntervalSince1970: 1_000_000)
        expect("policy-autostop", {
            RecordingActivityPolicy.autoStopsAt(startedAt: started, limitMinutes: 15)
                == started.addingTimeInterval(900)
                && RecordingActivityPolicy.autoStopsAt(startedAt: started, limitMinutes: 121)
                    == started.addingTimeInterval(7_200)
        }())
        let a1 = "a1", a2 = "a2", r1 = UUID(), r2 = UUID()
        expect("policy-stale", {
            RecordingActivityPolicy.staleActivityIDs(live: [], activeRecordingID: nil) == []
                && RecordingActivityPolicy.staleActivityIDs(live: [(a1, r1)], activeRecordingID: r1) == []
                && RecordingActivityPolicy.staleActivityIDs(live: [(a1, r1), (a2, r2)], activeRecordingID: r1) == [a2]
                && RecordingActivityPolicy.staleActivityIDs(live: [(a1, r1)], activeRecordingID: nil) == [a1]
        }())
        do {
            let encoded = try JSONEncoder().encode(RecordingActivityAttributes.ContentState())
            let decoded = try JSONDecoder().decode(RecordingActivityAttributes.ContentState.self, from: encoded)
            expect("contentstate-codable", decoded == RecordingActivityAttributes.ContentState())
        } catch {
            expect("contentstate-codable", false, error.localizedDescription)
        }

        // Behavioral lifecycle: only meaningful when the system allows
        // activities; the recording must never depend on them either way.
        guard manager.authorizationEnabled else {
            log("LA-SKIP activities-disabled (lifecycle steps need ActivityKit authorization)")
            log("LA-SELFTEST: PASS \(passed)/\(passed + failed)")
            return
        }

        func liveCount() -> Int {
            manager.systemActivities.filter { $0.activityState == .active }.count
        }
        func currentID() -> UUID? {
            manager.systemActivities.first(where: { $0.activityState == .active })?.attributes.recordingID
        }
        func describeActivities() -> String {
            manager.systemActivities
                .map { "\(String(describing: $0.activityState)):\($0.attributes.recordingID.uuidString.prefix(8))" }
                .joined(separator: " ")
        }
        func waitUntil(_ name: String, timeout: TimeInterval = 8, _ condition: @MainActor () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return condition()
        }

        // Clean slate from any previous run on this simulator.
        manager.purgeAll()
        expect("purge-previous", await waitUntil("purge") { liveCount() == 0 }, "count=\(liveCount())")

        manager.reconcileStale(activeRecordingID: nil)
        expect("reconcile-empty", await waitUntil("reconcile") { liveCount() == 0 }, "count=\(liveCount())")

        // Start after capture: the session starts, then the card appears.
        session.start(limitMinutes: 15)
        expect(
            "start-after-capture",
            await waitUntil("start") {
                liveCount() == 1 && currentID() == session.capture?.id
            },
            "count=\(liveCount())"
        )
        let startedAt = session.capture?.startedAt
        let autoStopsAt = session.capture?.autoStopsAt
        let shown = manager.systemActivities.first(where: { $0.activityState == .active })
        expect(
            "attributes-fixed",
            shown?.attributes.startedAt == startedAt && shown?.attributes.autoStopsAt == autoStopsAt,
            "started=\(String(describing: shown?.attributes.startedAt)) autoStop=\(String(describing: shown?.attributes.autoStopsAt))"
        )

        // Duplicate start events for the same capture are a no-op.
        if let running = session.capture {
            manager.captureStarted(recordingID: running.id, startedAt: running.startedAt, autoStopsAt: running.autoStopsAt)
        }
        expect(
            "dedupe-start",
            await waitUntil("dedupe") { liveCount() == 1 && currentID() == session.capture?.id },
            "count=\(liveCount())"
        )

        // A different capture supersedes: exactly one card at any moment.
        let supersededID = UUID()
        manager.captureStarted(
            recordingID: supersededID,
            startedAt: Date(),
            autoStopsAt: RecordingActivityPolicy.autoStopsAt(startedAt: Date(), limitMinutes: 15)
        )
        expect(
            "supersede-one-card",
            await waitUntil("supersede") { liveCount() == 1 && currentID() == supersededID },
            "count=\(liveCount()) id=\(String(describing: currentID()))"
        )

        // Manual stop: immediate dismissal. Goes through the session (the
        // production contract), so the mock owner is released too; a direct
        // manager call would leave it busy and skip the next start.
        session.stop(reason: .stopped)
        expect("end-immediate", await waitUntil("end") { liveCount() == 0 }, "count=\(liveCount())")

        // Restart: a later capture gets its own card. The system can take a
        // beat after a dismissal before accepting a new request (rapid
        // end/start cycles are throttled), so this poll is longer and the
        // failure detail carries the manager's own diagnostic.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        session.start(limitMinutes: 15)
        expect(
            "restart-after-end",
            await waitUntil("restart", timeout: 20) { liveCount() == 1 && currentID() == session.capture?.id },
            "count=\(liveCount()) states=[\(describeActivities())] lastEvent=\(manager.lastEvent ?? "nil")"
        )

        // Intent routing through the shared dispatcher: the card's Stop
        // button path, driven directly (a UI tap is not scriptable here).
        if let live = session.capture {
            do {
                try await RecordingActivityActionDispatcher.perform(recordingID: live.id.uuidString, action: "stop")
            } catch {
                log("LA-NOTE dispatcher-stop error: \(error.localizedDescription)")
            }
            let dismissed = await waitUntil("intent") { liveCount() == 0 }
            expect(
                "intent-routing-stop",
                session.capture == nil && dismissed,
                "session=\(session.capture == nil ? "stopped" : "running") count=\(liveCount())"
            )
        } else {
            expect("intent-routing-stop", false, "no live capture to route")
        }
        // A stale/mismatched id never stops a capture.
        session.start(limitMinutes: 15)
        // The guard check below must not race the queued ActivityKit request:
        // even if the card was already live when start() returned, wait for
        // liveCount==1 with the current capture's id before asserting.
        _ = await waitUntil("guard-live", timeout: 20) {
            liveCount() == 1 && currentID() == session.capture?.id
        }
        if let live = session.capture {
            do {
                try await RecordingActivityActionDispatcher.perform(recordingID: UUID().uuidString, action: "stop")
                expect("intent-guard", false, "mismatched id was accepted")
            } catch {
                expect("intent-guard", session.capture?.id == live.id, "guard dropped the capture")
            }
        }

        log("LA-SELFTEST: PASS \(passed)/\(passed + failed)")

        // Phase 2 (script-driven): leave one card running, then the script
        // terminates the process to orphan it. The marker is printed ONLY
        // when the system really shows a card, so the script's process-death
        // phase never runs vacuously.
        if session.capture == nil {
            session.start(limitMinutes: 15)
            // Give a throttled request the same longer window as above.
            _ = await waitUntil("phase2", timeout: 20) { liveCount() == 1 }
        }
        if liveCount() == 1, let live = session.capture {
            log("LA-STEP live-capture-started id=\(live.id.uuidString) autoStopsAt=\(live.autoStopsAt.timeIntervalSince1970) states=[\(describeActivities())]")
        } else {
            failed += 1
            log("LA-FAIL live-capture-for-death-phase — states=[\(describeActivities())] lastEvent=\(manager.lastEvent ?? "nil")")
        }
    }

    // MARK: Reconcile after process death

    private static func runReconcile(session: MockCaptureSession) async {
        let manager = session.manager
        func liveCount() -> Int {
            manager.systemActivities.filter { $0.activityState == .active }.count
        }
        // The relaunch wiring: capture cannot outlive the process, so any
        // card still showing is stale by definition.
        let found = liveCount()
        log("LA-RECONCILE: found=\(found)")
        manager.reconcileStale(activeRecordingID: nil)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline && liveCount() > 0 {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if liveCount() == 0 {
            log("LA-RECONCILE: clean count=0")
        } else {
            log("LA-RECONCILE: dirty count=\(liveCount())")
        }
    }

    private static func log(_ line: String) {
        print(line)
        fflush(stdout)
    }
}
