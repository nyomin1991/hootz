import Foundation
import Vision

@main
struct CheckScreen {
    static func main() throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let path = arguments.first, arguments.count > 1 else {
            throw ScreenCheckError("Usage: check-screen IMAGE EXPECTED_TEXT ...")
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(url: URL(fileURLWithPath: path)).perform([request])
        let text = (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ")
        for expected in arguments.dropFirst() where text.localizedCaseInsensitiveContains(expected) == false {
            throw ScreenCheckError("Expected “\(expected)” in screenshot. Recognized: \(text)")
        }
        print("Screen check passed: \(arguments.dropFirst().joined(separator: ", "))")
    }
}

private struct ScreenCheckError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
