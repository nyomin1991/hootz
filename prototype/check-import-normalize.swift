import Foundation

// Standalone harness for AudioImportNormalizerSelfTest (C5 second
// increment). Compile with the store/parts files it exercises, e.g.:
//   swiftc AudioImportStore.swift CapturePartStore.swift \
//     CapturePartReader.swift AudioImportNormalizer.swift \
//     check-import-normalize.swift -o /tmp/check-import-normalize
//   /tmp/check-import-normalize
// Runs in a fresh temporary root and cleans up only what it created.

@main
struct CheckImportNormalize {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "hootz-import-normalize-check-\(UUID().uuidString)", directoryHint: .isDirectory)
        try await AudioImportNormalizerSelfTest.run(root: root)
        print("Import normalization checks passed: 22.05 kHz converter path with exact source frames, 16 kHz exact bypass, fingerprint/byte-count refusal without scratch, cancellation race, original byte-identical throughout.")
    }
}
