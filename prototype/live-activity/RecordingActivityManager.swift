//
//  RecordingActivityManager.swift
//  Hootz Live Activity prototype
//
//  App-side lifecycle owner for the recording Live Activity. The recording
//  itself NEVER depends on this manager: every ActivityKit failure is
//  swallowed into `lastEvent` and capture continues untouched.
//
//  Structure follows Omi's LiveActivityManager (MIT, commit ca75d17):
//  serialized operations via a chained task, a self-observing
//  didBecomeActive reconcile (a card alive at relaunch was left by a process
//  that was killed or crashed — its recording died with it, so it closes
//  before anything else), and a bounded end-all at termination. Hootz's
//  manager is smaller: no Flutter channel, no owner handshake, no
//  user-facing enabled toggle, no per-state republishing, and every end uses
//  the `.immediate` dismissal policy required here (Omi fades a final
//  "ended" state; Hootz's card must never claim a recording is running
//  after it stops, so no final content is displayed at all).
//
//  Lifecycle contract:
//  * start  — only AFTER capture actually started, i.e. after
//    `AVAudioRecorder.record(forDuration:)` returned true (never on the
//    Record button tap, never while a permission prompt is pending).
//  * finish — on manual stop, on the timed recording-limit stop, and on the
//    audio-session interruption; all routes end the activity immediately.
//  * reconcile — whenever the app becomes active (including the launch after
//    process death), dismiss every activity that is not the current capture.
//
//  Integration (exact call sites in live-activity/README.md): the manager
//  self-observes activation and termination, so the only required wiring is
//  captureStarted(...) after the recorder is running, captureEnded(...) in
//    `SpeechProbe.stop(interrupted:)`, and the dispatcher handler in the app
//  root that routes the card's Stop button to the same stop flow.
//

import ActivityKit
import Foundation
import UIKit

@MainActor
final class RecordingActivityManager {
    /// One manager per process; the controller allows one recording.
    static let shared = RecordingActivityManager()

    /// Why a Live Activity finished. Informational only: with immediate
    /// dismissal nothing user-facing depends on the reason.
    enum FinishReason: String {
        case stopped
        case timedOut
        case interrupted
        case superseded
        case staleAfterRelaunch
        /// C2 pause-for-privacy: the card is dismissed because the app paused
        /// capture — no audio is being captured, so the lock screen must not
        /// show a live capture card.
        case paused
    }

    /// In-process handle to the activity for the current capture.
    private var activity: Activity<RecordingActivityAttributes>?

    /// Serialized delivery chain: start/stop/reconcile events never interleave.
    private var delivery: Task<Void, Never>?

    private var activeObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    /// Human-readable diagnostic for the last lifecycle event. In-memory on
    /// purpose: no persistence, no product coupling.
    private(set) var lastEvent: String?

    // MARK: Public API (non-async: safe to call from sync stop paths)

    /// Whether the system allows this app to request Live Activities.
    var authorizationEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    /// All Hootz recording activities the system currently shows for this
    /// app, including ones orphaned by a previous process.
    var systemActivities: [Activity<RecordingActivityAttributes>] {
        Activity<RecordingActivityAttributes>.activities
    }

    /// Call only after capture actually started (the recorder is running).
    /// A repeat call with the same `recordingID` is a no-op (guards duplicate
    /// start events); a different ID supersedes the previous activity.
    func captureStarted(recordingID: UUID, startedAt: Date, autoStopsAt: Date) {
        enqueue { [weak self] in
            await self?.performStart(recordingID: recordingID, startedAt: startedAt, autoStopsAt: autoStopsAt)
        }
    }

    /// Ends the activity for the current capture with immediate dismissal.
    /// Safe from every stop path (manual, timed limit, interruption); a
    /// no-op when no activity exists.
    func captureEnded(reason: FinishReason) {
        enqueue { [weak self] in
            await self?.performEnd(reason: reason)
        }
    }

    /// Ends every Hootz recording activity that is not `activeRecordingID`.
    /// The launch wiring passes nil (capture cannot outlive the process, so
    /// any card still showing is stale); pass the current capture's id to
    /// keep that one card alive.
    func reconcileStale(activeRecordingID: UUID?) {
        enqueue { [weak self] in
            await self?.performReconcile(activeRecordingID: activeRecordingID)
        }
    }

    /// Test/teardown helper: dismiss everything this app shows.
    func purgeAll() {
        enqueue { [weak self] in
            guard let self else { return }
            for candidate in self.systemActivities {
                await self.end(candidate, reason: .superseded)
            }
        }
    }

    // MARK: Lifecycle

    private init() {
        // Relaunch after process death, or any activation: close cards that
        // are not the current capture before anything else runs. This fires
        // at first activation too, so no root wiring is required for the
        // stale-after-death path — the root call is defensive only.
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.enqueue { [weak self] in
                    guard let self else { return }
                    let current = self.activity?.attributes.recordingID
                    await self.performReconcile(activeRecordingID: current)
                }
            }
        }
        // Graceful termination: nothing will update or dismiss the card
        // afterwards, so end it now, bounded so termination never stalls.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            Self.endAllBeforeTermination()
        }
    }

    /// The app is terminating, so nothing will update the card again: close
    /// it and the island now instead of leaving them to go stale. The wait
    /// is bounded; a killed process is covered by the launch reconcile.
    nonisolated static func endAllBeforeTermination() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for activity in Activity<RecordingActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    // MARK: Serialized operations

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = delivery
        delivery = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private func performStart(recordingID: UUID, startedAt: Date, autoStopsAt: Date) async {
        if let existing = activity {
            if existing.attributes.recordingID == recordingID { return }
            await end(existing, reason: .superseded)
        }
        guard authorizationEnabled else {
            lastEvent = "Live Activities are disabled; capture continues without the card."
            return
        }
        do {
            // pushType nil: local activity only, no APNs token, no updates.
            // staleDate nil: the card is never republished, so it must not
            // go system-stale — the clock is system-rendered.
            activity = try Activity.request(
                attributes: RecordingActivityAttributes(
                    recordingID: recordingID, startedAt: startedAt, autoStopsAt: autoStopsAt
                ),
                content: ActivityContent(state: RecordingActivityAttributes.ContentState(), staleDate: nil),
                pushType: nil
            )
            lastEvent = "Recording card shown."
        } catch {
            lastEvent = "Recording card unavailable: \(error.localizedDescription)"
        }
    }

    private func performEnd(reason: FinishReason) async {
        guard let current = activity else { return }
        await end(current, reason: reason)
    }

    private func performReconcile(activeRecordingID: UUID?) async {
        let live = systemActivities
        let stale = RecordingActivityPolicy.staleActivityIDs(
            live: live.map { (activityID: $0.id, recordingID: $0.attributes.recordingID) },
            activeRecordingID: activeRecordingID
        )
        for candidate in live where stale.contains(candidate.id) {
            await end(candidate, reason: .staleAfterRelaunch)
        }
        // Defensive adoption: a capture is genuinely running but the
        // in-memory handle is gone — adopt the matching activity so a later
        // captureEnded still dismisses it. Unreachable in the current app
        // (recording cannot survive the process), kept so reconcile stays
        // correct under partial state loss.
        if activity == nil, let active = activeRecordingID,
           let match = live.first(where: {
               $0.attributes.recordingID == active
                   && $0.activityState != .ended && $0.activityState != .dismissed
           }) {
            activity = match
        }
    }

    /// Immediate dismissal, no final content, no fade: the recording card
    /// must stop claiming a recording the instant one is not running. Ending
    /// an already-ended or dismissed activity is harmless.
    private func end(
        _ target: Activity<RecordingActivityAttributes>,
        reason: FinishReason
    ) async {
        if activity?.id == target.id {
            activity = nil
        }
        await target.end(nil, dismissalPolicy: .immediate)
        lastEvent = "Recording card dismissed (\(reason.rawValue))."
    }
}
