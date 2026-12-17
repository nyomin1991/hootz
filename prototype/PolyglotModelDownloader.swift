import CryptoKit
import Foundation

/// Downloads the pinned Polyglot-Lion 8bit model files on demand into app
/// storage and reports progress via SpeechEngineSettings.shared.
///
/// Files are fetched into a hidden, backup-excluded staging directory on the
/// same volume as the final folder, validated (exact size for every file and
/// streaming SHA-256 for LFS-backed files), and only then atomically promoted
/// by renaming staging into place together with a revision marker. Cancelled
/// or failed attempts always remove the staging directory.
@MainActor
final class PolyglotModelDownloader {
    static let shared = PolyglotModelDownloader()

    private var activeTask: Task<Void, Never>?

    private init() {}

    func download() async {
        // Guard against overlapping attempts: while one install task is alive
        // (including during its cancellation cleanup) no second task starts.
        guard activeTask == nil else { return }
        if PolyglotModel.isInstalled() {
            SpeechEngineSettings.shared.setPolyglotState(.installed)
            return
        }

        let task = Task { await self.performInstall() }
        activeTask = task
        await task.value
        activeTask = nil
    }

    func cancel() {
        activeTask?.cancel()
    }

    private func performInstall() async {
        let settings = SpeechEngineSettings.shared
        var staging = PolyglotModel.stagingDirectory
        let manifest = PolyglotModel.manifest

        // Drop any stale staging directory from an earlier attempt.
        let files = FileManager.default

        do {
            if files.fileExists(atPath: staging.path) { try files.removeItem(at: staging) }
            try files.createDirectory(at: staging, withIntermediateDirectories: true)
            try staging.setResourceValues(Self.excludeFromBackupValues())

            settings.setPolyglotState(.downloading(0))

            var completedBytes: Int64 = 0
            let totalBytes = PolyglotModel.approximateDownloadBytes
            for spec in manifest {
                try Task.checkCancellation()
                try await downloadFile(spec, into: staging)
                completedBytes += spec.expectedBytes
                settings.setPolyglotState(
                    .downloading(min(Double(completedBytes) / Double(totalBytes), 0.99))
                )
            }

            // The safetensors index must exist and must only reference shards
            // that are part of the pinned manifest.
            let shards = try Self.shardNames(fromIndexIn: staging)
            let expectedShards = Set(manifest.map(\.name).filter { $0.hasSuffix(".safetensors") })
            guard Set(shards) == expectedShards else {
                throw PolyglotDownloadError.indexShardMismatch
            }

            // Full validation (sizes everywhere, streaming SHA-256 for the
            // weights) before anything is promoted into place.
            try await Self.validate(manifest, in: staging)

            try Task.checkCancellation()
            try Self.promote(staging: staging)

            settings.setPolyglotState(.installed)
        } catch {
            try? files.removeItem(at: staging)
            if Task.isCancelled {
                settings.setPolyglotState(.notDownloaded)
            } else {
                settings.setPolyglotState(.failed("Download stopped: \(shortMessage(for: error))"))
            }
        }
    }

    // MARK: - Downloading

    private func downloadFile(_ spec: PolyglotModel.FileSpec, into staging: URL) async throws {
        guard let url = URL(string: spec.name, relativeTo: Self.downloadBaseURL) else {
            throw URLError(.badURL)
        }
        let request = URLRequest(url: url.absoluteURL)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        // Structured await: cancelling the install task cancels the transfer.
        let (source, response) = try await session.download(for: request)
        if Task.isCancelled { throw CancellationError() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw PolyglotDownloadError.httpFailure(
                (response as? HTTPURLResponse)?.statusCode ?? -1
            )
        }

        let destination = staging.appending(path: spec.name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: source, to: destination)

        guard spec.matchesSize(of: destination) else {
            throw PolyglotDownloadError.sizeMismatch(spec.name)
        }
    }

    private static var downloadBaseURL: URL {
        URL(string: "https://huggingface.co/\(PolyglotModel.repoID)/resolve/\(PolyglotModel.revision)/")!
    }

    // MARK: - Validation

    @concurrent
    private static func validate(_ manifest: [PolyglotModel.FileSpec], in staging: URL) async throws {
        for spec in manifest {
            let url = staging.appending(path: spec.name)
            guard spec.matchesSize(of: url) else {
                throw PolyglotDownloadError.sizeMismatch(spec.name)
            }
            if let expected = spec.sha256, try sha256(ofFileAt: url) != expected {
                throw PolyglotDownloadError.checksumMismatch(spec.name)
            }
        }
    }

    nonisolated private static func sha256(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Promotion

    /// Atomically swaps the validated staging directory into the final model
    /// directory and records the pinned revision. Staging and the final folder
    /// are siblings in Application Support, so this is a same-volume rename.
    private static func promote(staging: URL) throws {
        let finalDirectory = PolyglotModel.modelDirectory

        try PolyglotModel.revision.write(
            to: staging.appending(path: PolyglotModel.revisionMarkerFileName),
            atomically: true,
            encoding: .utf8
        )

        if FileManager.default.fileExists(atPath: finalDirectory.path) {
            try FileManager.default.removeItem(at: finalDirectory)
        }
        try FileManager.default.moveItem(at: staging, to: finalDirectory)
    }

    // MARK: - Helpers

    private static func excludeFromBackupValues() -> URLResourceValues {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        return values
    }

    private static func shardNames(fromIndexIn directory: URL) throws -> [String] {
        let indexURL = directory.appending(path: "model.safetensors.index.json")
        guard let data = try? Data(contentsOf: indexURL) else {
            throw PolyglotDownloadError.missingIndex
        }
        guard
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let weightMap = object["weight_map"] as? [String: String]
        else {
            throw PolyglotDownloadError.missingIndex
        }
        return Set(weightMap.values).sorted()
    }

    private func shortMessage(for error: Error) -> String {
        if let download = error as? PolyglotDownloadError { return download.message }
        return (error as? URLError).map { $0.localizedDescription }
            ?? error.localizedDescription
    }

    private enum PolyglotDownloadError: LocalizedError {
        case httpFailure(Int)
        case sizeMismatch(String)
        case checksumMismatch(String)
        case missingIndex
        case indexShardMismatch

        var message: String {
            switch self {
            case .httpFailure(let code): "server returned \(code). Try again."
            case .sizeMismatch(let name): "incomplete file (\(name)). Try again."
            case .checksumMismatch(let name): "corrupt file (\(name)). Try again."
            case .missingIndex: "model index missing. Try again."
            case .indexShardMismatch: "unexpected model shards. Try again."
            }
        }

        var errorDescription: String? { message }
    }
}
