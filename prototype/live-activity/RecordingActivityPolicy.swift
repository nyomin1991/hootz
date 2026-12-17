//
//  RecordingActivityPolicy.swift
//  Hootz Live Activity prototype
//
//  Pure capture-card decisions, deliberately free of ActivityKit (and UIKit)
//  so the same file compiles for the macOS host and its XCTest bundle:
//  policy tests run the real decision, not a reimplementation. This mirrors
//  Omi's CapturePresentationPolicy separation (MIT, commit ca75d17); Hootz's
//  policy is smaller because a phone recording always shows exactly one card
//  — there is no pendant taxonomy, no notice escalation, no per-user toggle.
//

import Foundation

/// Recording-card decisions shared by the app and the tests.
enum RecordingActivityPolicy {
    /// Mirrors the controller's 1...120-minute recording limit clamp, so the
    /// card's auto-stop deadline always agrees with `record(forDuration:)`.
    static func clampLimitMinutes(_ minutes: Int) -> Int {
        min(max(minutes, 1), 120)
    }

    /// The fixed auto-stop deadline for a capture that started at `startedAt`
    /// with `limitMinutes` (already clamped). The widget's timer interval and
    /// auto-stop progress both derive from this date.
    static func autoStopsAt(startedAt: Date, limitMinutes: Int) -> Date {
        startedAt.addingTimeInterval(Double(clampLimitMinutes(limitMinutes)) * 60)
    }

    /// Which live activities are stale: everything that is not the current
    /// capture. Recording cannot outlive the app process — AVAudioRecorder
    /// dies with it — and ids are never reused, so with `activeRecordingID`
    /// nil (launch, process death) every Hootz recording activity the system
    /// still shows is stale by definition and must be dismissed immediately.
    /// `Activity.id` is String in the iOS 27 SDK (UUID in the 16.2 API), so
    /// the decision is stated in system ids, not UUIDs.
    static func staleActivityIDs(
        live: [(activityID: String, recordingID: UUID)],
        activeRecordingID: UUID?
    ) -> Set<String> {
        var stale = Set<String>()
        for item in live where item.recordingID != activeRecordingID {
            stale.insert(item.activityID)
        }
        return stale
    }
}
