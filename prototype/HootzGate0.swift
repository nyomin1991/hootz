import Foundation
import FoundationModels
import Speech
import SwiftUI

@main
struct HootzGate0App: App {
    var body: some Scene {
        WindowGroup {
#if PERSONAL_BETA
            HootzRootView()
#elseif MEETING_HISTORY
            NavigationStack { Gate0View() }
#else
            Gate0View()
#endif
        }
    }
}

private struct Gate0View: View {
    @AppStorage("gate0.upgradeMarker") private var savedMarker = ""
    @State private var draftMarker = ""

    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
        as? String ?? "unknown"

    var body: some View {
        Form {
            Section("Installation") {
                Text("Build \(build)")
                Text("Bundle: \(Bundle.main.bundleIdentifier ?? "unknown")")
            }

            Section("Upgrade marker") {
                TextField("Enter a test marker", text: $draftMarker)
                Button("Save marker") {
                    savedMarker = draftMarker
                }
                .disabled(draftMarker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if savedMarker.isEmpty {
                    Text("No marker saved")
                } else {
                    Text("Saved marker: \(savedMarker)")
                }
            }

            Section("Runtime capability") {
                Text("SpeechTranscriber: \(SpeechTranscriber.isAvailable ? "available" : "unavailable")")
                switch SystemLanguageModel.default.availability {
                case .available:
                    Text("SystemLanguageModel: available")
                case .unavailable(let reason):
                    Text("SystemLanguageModel: unavailable (\(String(describing: reason)))")
                @unknown default:
                    Text("SystemLanguageModel: unknown")
                }
            }
#if GATE1
            Gate1Sections()
#endif
        }
        .navigationTitle("Hootz")
    }
}
