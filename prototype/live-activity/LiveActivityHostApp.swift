//
//  LiveActivityHostApp.swift
//  Hootz Live Activity prototype host (SIMULATOR VERIFICATION ONLY)
//
//  Minimal standalone host so the widget extension and the lifecycle manager
//  can be packaged, installed and exercised on the simulator WITHOUT
//  touching the production app: the real HootzGate0 app has its own @main,
//  and wiring is a documented follow-up (live-activity/README.md). This file
//  is never compiled into the integration build.
//
//  "Capture" here is a mock session with the same lifecycle contract as the
//  real recorder: the Live Activity starts only after the mock session is
//  actually running, and every stop path ends it. No microphone, no audio,
//  no storage — state is private to the process.
//

import SwiftUI

@main
struct LiveActivityHostApp: App {
    @State private var session = MockCaptureSession()

    var body: some Scene {
        WindowGroup {
            LiveActivityHostView(session: session)
                .task { await LiveActivitySelfTest.runIfNeeded(session: session) }
        }
    }
}

/// Prototype stand-in for `SpeechProbe`'s recorder slice: same lifecycle
/// contract, none of the audio. The dispatcher handler is the mock version
/// of the production wiring the README describes for the app root.
@MainActor
@Observable
final class MockCaptureSession {
    struct MockCapture: Identifiable {
        let id: UUID
        let startedAt: Date
        let autoStopsAt: Date
    }

    private(set) var capture: MockCapture?
    let manager = RecordingActivityManager.shared

    init() {
        RecordingActivityActionDispatcher.handler = { [weak self] recordingID, action in
            guard action == "stop", let self, self.capture?.id.uuidString == recordingID else {
                throw RecordingActivityActionError.unavailable
            }
            self.stop(reason: .stopped)
        }
    }

    /// Mock equivalent of the guarded `SpeechProbe.start()` flow: the
    /// recorder must actually be running before the card may appear.
    func start(limitMinutes: Int = 15) {
        guard capture == nil else { return }
        let id = UUID()
        let startedAt = Date()
        let autoStopsAt = RecordingActivityPolicy.autoStopsAt(startedAt: startedAt, limitMinutes: limitMinutes)
        capture = MockCapture(id: id, startedAt: startedAt, autoStopsAt: autoStopsAt)
        // Only after the "recorder" is running — the production contract.
        manager.captureStarted(recordingID: id, startedAt: startedAt, autoStopsAt: autoStopsAt)
    }

    /// All stop paths (manual, dispatcher/intent, selftest) funnel here, as
    /// every real stop funnels into `SpeechProbe.stop(interrupted:)`.
    func stop(reason: RecordingActivityManager.FinishReason = .stopped) {
        guard capture != nil else { return }
        capture = nil
        manager.captureEnded(reason: reason)
    }
}

/// Tiny manual-poking screen: status, start/stop, and the manager's
/// diagnostics. Automated verification runs through LiveActivitySelfTest.
private struct LiveActivityHostView: View {
    let session: MockCaptureSession

    var body: some View {
        Form {
            Section("Prototype host") {
                Text("Mock capture session driving the recording Live Activity. Production wiring is in live-activity/README.md.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                LabeledContent("Live Activities", value: session.manager.authorizationEnabled ? "enabled" : "disabled")
                LabeledContent("Card shown", value: session.manager.systemActivities.isEmpty ? "no" : "yes")
                LabeledContent("Last event", value: session.manager.lastEvent ?? "—")
            }
            Section("Mock capture") {
                if let capture = session.capture {
                    LabeledContent("Started", value: capture.startedAt.formatted(date: .omitted, time: .standard))
                    LabeledContent("Auto-stops", value: capture.autoStopsAt.formatted(date: .omitted, time: .standard))
                    Button("Stop capture", role: .destructive) {
                        session.stop()
                    }
                } else {
                    Button("Start 15-minute mock capture") {
                        session.start()
                    }
                }
            }
        }
        .navigationTitle("Live Activity")
    }
}
