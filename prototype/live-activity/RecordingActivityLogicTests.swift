//
//  RecordingActivityLogicTests.swift
//  Hootz Live Activity prototype
//
//  Hostless XCTest for the ActivityKit-free policy (the same separation Omi
//  uses so "the host-compiled policy tests run the real decision"). These
//  compile anywhere Foundation does — including a plain macOS xctest run —
//  because RecordingActivityPolicy deliberately imports nothing else. The
//  ActivityKit-dependent behavior (request, end, reconcile, dispatcher) is
//  covered by LiveActivitySelfTest inside the prototype host app on the
//  simulator.
//
//  Build (see verify-on-mac.sh):
//    macOS host:  swiftc RecordingActivityLogicTests.swift
//                 RecordingActivityPolicy.swift -framework XCTest -o Tests
//    iOS sim:     same sources, -sdk iphonesimulator
//

import XCTest

// The tests compile into the same module as RecordingActivityPolicy (the
// bundle is built from these sources plus the policy file), so plain
// references need no @testable import.

final class RecordingActivityPolicyTests: XCTestCase {

    // MARK: Recording limit clamp

    func testClampBounds() {
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(0), 1)
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(-5), 1)
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(1), 1)
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(60), 60)
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(120), 120)
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(121), 120)
        XCTAssertEqual(RecordingActivityPolicy.clampLimitMinutes(10_000), 120)
    }

    // MARK: Auto-stop deadline

    func testAutoStopsAtMatchesRecorderDuration() {
        let started = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(
            RecordingActivityPolicy.autoStopsAt(startedAt: started, limitMinutes: 15),
            started.addingTimeInterval(900)
        )
        // The deadline is clamped exactly like record(forDuration:).
        XCTAssertEqual(
            RecordingActivityPolicy.autoStopsAt(startedAt: started, limitMinutes: 121),
            started.addingTimeInterval(7_200)
        )
    }

    // MARK: Stale decision

    func testNoActivitiesMeansNothingStale() {
        XCTAssertTrue(RecordingActivityPolicy.staleActivityIDs(live: [], activeRecordingID: nil).isEmpty)
    }

    func testActiveCaptureIsKept() {
        let activityID = "activity-1", recordingID = UUID()
        XCTAssertEqual(
            RecordingActivityPolicy.staleActivityIDs(live: [(activityID, recordingID)], activeRecordingID: recordingID),
            []
        )
    }

    func testOtherRecordingIsStale() {
        let keepID = "keep", dropID = "drop", keepRecording = UUID(), dropRecording = UUID()
        XCTAssertEqual(
            RecordingActivityPolicy.staleActivityIDs(
                live: [(keepID, keepRecording), (dropID, dropRecording)], activeRecordingID: keepRecording
            ),
            [dropID]
        )
    }

    func testEverythingIsStaleAfterProcessDeath() {
        // Capture cannot outlive the process, so on relaunch (nil active id)
        // every card still showing is stale by definition.
        XCTAssertEqual(
            RecordingActivityPolicy.staleActivityIDs(
                live: [("a", UUID()), ("b", UUID())], activeRecordingID: nil
            ),
            ["a", "b"]
        )
    }

    func testStaleDecisionNeverKeepsAnUnknownRecording() {
        // The active id that matches nothing ends everything: partial state
        // loss must fail toward dismissal, never toward a stuck card.
        XCTAssertEqual(
            RecordingActivityPolicy.staleActivityIDs(live: [("a", UUID())], activeRecordingID: UUID()),
            ["a"]
        )
    }
}
