//
//  RecordingActivityAttributes.swift
//  Hootz Live Activity prototype
//
//  Shared identity for the recording Live Activity. This ONE file is compiled
//  into BOTH the Hootz app binary and the HootzRecordingActivity widget
//  extension binary — there is no shared framework in the direct swiftc
//  build, so the same source is the contract. Never fork, rename, or reshape
//  it in one target: ActivityKit matches the type by name and shape across
//  the process boundary, and both binaries must change together.
//
//  Architecture note: the file layout and the action-dispatcher pattern below
//  follow Omi's MIT-licensed implementation (github.com/BasedHardware/Omi,
//  commit ca75d17) — attributes + routing contract in one shared file, with
//  the handler installed only in the app. No Omi code is copied; branding,
//  state and behavior are Hootz's own (see live-activity/README.md).
//
//  Frozen scope rules for the first pass (see live-activity/README.md):
//  * Zero push: activities are requested with `pushType: nil`, no APNs
//    entitlement, no update channel of any kind.
//  * Zero account, transcript, or title data: the card is pure recording
//    status. A meeting title only exists after transcription, which runs
//    after the recording — and therefore the activity — is already gone.
//  * The elapsed time is NOT app-driven: the widget renders the system
//    provided monotonic `Text(timerInterval:)` from the fixed dates below,
//    which keeps ticking while the extension process is suspended.
//

import ActivityKit
import Foundation

/// Static identity of one capture session's Live Activity.
///
/// * `recordingID` equals the controller's `PendingRecording.id`, so a stale
///   activity left behind by process death can be told apart from a genuinely
///   running capture (the controller allows at most one recorder, and ids are
///   never reused).
/// * `startedAt` is the capture start the elapsed timer counts from — the
///   same date the in-app recorder card shows (`probe.recordingStartedAt`).
/// * `autoStopsAt` mirrors the `AVAudioRecorder.record(forDuration:)` limit:
///   a deadline fixed once when capture actually started, never re-derived.
struct RecordingActivityAttributes: ActivityAttributes {
    let recordingID: UUID
    let startedAt: Date
    let autoStopsAt: Date

    /// Deliberately empty: every finish path ends the activity with the
    /// `.immediate` dismissal policy, so no final content is ever shown.
    /// Hootz never republishes the activity (the system timer renders the
    /// clock), so there is no busy/ended state to carry either — unlike a
    /// republished activity, nothing here can go stale between updates.
    /// If it ever gains a field, the app AND extension binaries must be
    /// rebuilt together.
    struct ContentState: Codable, Hashable {}
}

/// Intent routing for the card's Stop button. Lives in both targets, but the
/// handler is installed only in the app: the extension renders the button,
/// it never touches the recorder. A cold intent launches Hootz in the
/// background, and the app installs its handler once its root task runs,
/// which can take a moment on slower devices — hence the bounded wait.
@MainActor
enum RecordingActivityActionDispatcher {
    /// (recordingID, action) — "stop" is the only action in the first pass.
    typealias Handler = (String, String) async throws -> Void
    static var handler: Handler?

    static func perform(recordingID: String, action: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let handler {
                try await handler(recordingID, action)
                return
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw RecordingActivityActionError.unavailable
    }
}

enum RecordingActivityActionError: LocalizedError {
    case unavailable
    var errorDescription: String? {
        NSLocalizedString("Open Hootz to stop this recording", comment: "Live Activity action failure")
    }
}
