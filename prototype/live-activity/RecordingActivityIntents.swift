//
//  RecordingActivityIntents.swift
//  Hootz Live Activity prototype
//
//  The Live Activity's Stop button. Compiled into both the app and the
//  widget extension, exactly like Omi's OmiCaptureIntents (MIT, ca75d17):
//  the `#if compiler(>=6.4)` gate keeps builds that must emit no App Intents
//  metadata free of them; Hootz releases build with Xcode 27 (Swift 6.4),
//  which always includes this file. The parameters are deliberately
//  string-valued (App Intents parameters cannot be UUIDs) and the intent is
//  not discoverable, so it adds no Siri phrases — the app's Siri surface is
//  separate and unchanged.
//
//  perform() runs in the app process (the system launches Hootz in the
//  background for a cold intent) and routes through the shared dispatcher
//  whose handler the app installs; the extension only renders the button.
//

#if compiler(>=6.4)
import AppIntents

struct RecordingControlIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Control Hootz recording"
    /// Not a Siri phrase; only reachable from the Live Activity's button.
    static var isDiscoverable: Bool = false

    @Parameter(title: "Recording") var recordingID: String
    @Parameter(title: "Action") var action: String

    init() {}

    init(recordingID: String, action: String) {
        self.recordingID = recordingID
        self.action = action
    }

    func perform() async throws -> some IntentResult {
        try await RecordingActivityActionDispatcher.perform(recordingID: recordingID, action: action)
        return .result()
    }
}
#endif
