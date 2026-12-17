//  Hootz — AudioImportStore.swift
//  Build 16 · C4 first increment (isolated import staging/validation).
//
//  This file has no dependency on the live recorder, Gate1Sections,
//  transcription, or SwiftUI. The C4 import-flow UI (AudioImportFlowView)
//  stages through this actor, confirms an occurrence date in the preview,
//  and commits; a future C5 queue adopts committed manifests. This store
//  must not start transcription or add a second queue.
//
//  What it does:
//    · Accepts one or more user-selected M4A, MP3 or WAV URLs (including
//      Voice Memos exports), starts security-scoped access when the URL
//      offers it, and reads through `NSFileCoordinator` so Files providers
//      materialize the source safely.
//    · Copies the source byte-for-byte into an app-owned staging directory
//      without modifying the source. Memory stays bounded: the copy and the
//      SHA-256 pass use one 1 MiB chunk at a time.
//    · Validates the staged copy with AVFoundation (playable, audio track,
//      precise duration) and rejects unreadable, unsupported, damaged and
//      empty audio with a typed per-item error.
//    · Writes a durable, protected manifest per candidate containing a
//      candidate ID, a source ID, the display name (display only — never a
//      path component), duration, suggested date, SHA-256 and state.
//    · Provides safe discard (staged only) and simple durable commit/adopt
//      semantics for a future work queue. It does not start transcription and
//      does not add a second queue.
//
//  Staging format (fixed, documented):
//    Application Support/HootzAudioImports/                 (backup-excluded)
//      <candidateUUID>/
//        manifest.json                                     (protected)
//        audio.m4a | audio.mp3 | audio.wav                 (protected)
//
//    The directory name is the candidate UUID; the audio file name is fixed
//    from the validated format. A display name is never used to build a path.
//    The manifest is versioned JSON with sorted keys. On iOS, audio is
//    created exclusively, set to `.completeUnlessOpen` and verified before
//    any bytes are written; after close a best-effort upgrade to `.complete`
//    is made. macOS local self-checks skip the protection assertion because
//    macOS does not support the iOS file-protection key. The staging root,
//    candidate directory, audio file and manifest are excluded from backup;
//    failure to exclude the audio or manifest throws.
//
//  Concurrency: `AudioImportStore` is an actor. Call `stage` from a SwiftUI
//  `Task`; copy and AVFoundation validation run off the main actor. Chunk
//  boundaries and AVFoundation loads are cancellation points, and every
//  failed/cancelled stage removes only the candidate directory it created.
//
//  Verification limits: this increment validates the container, audio track,
//  playability and duration. It does not decode the whole file, so a file
//  with a valid container but damaged interior frames can still be reported
//  as playable; full decode checks belong to the transcription step. Real
//  M4A/MP3/Voice Memos, Files-provider coordination, file protection and
//  backup exclusion still require Mac/device verification.

import AVFoundation
import CryptoKit
import Darwin
import Foundation

// MARK: - Errors

enum AudioImportError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedFormat(String)
    case unreadableSource(String)
    case coordinationFailed(String)
    case notARegularFile
    case emptySourceFile
    case sourceTooLarge(Int64, limit: Int64)
    case sourceChangedDuringCopy(expected: Int64, actual: Int64)
    case copyFailed(String)
    case stagingUnavailable(String)
    case protectionNotApplied(String)
    case backupExclusionFailed(String)
    case damagedAudio(String)
    case noAudioTrack
    case emptyAudio
    case durationUnavailable
    case manifestUnreadable(String)
    case manifestWriteFailed(String)
    case unsupportedManifestVersion(Int)
    case candidateNotFound(UUID)
    case candidateAlreadyCommitted(UUID)
    case duplicateImport(existingCandidateID: UUID?)
    case stagedFileMissing
    case stagedFileSizeMismatch(expected: Int64, actual: Int64)
    case fingerprintMismatch
    case discardFailed(String)
    case commitFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            "“\(ext.isEmpty ? "This file" : ".\(ext)")” is not an M4A, MP3 or WAV audio file."
        case .unreadableSource(let why):
            "The selected file could not be read: \(why). It may be unavailable, protected, or still downloading."
        case .coordinationFailed(let why):
            "The file provider could not coordinate access: \(why)."
        case .notARegularFile:
            "The selected item is not a regular file."
        case .emptySourceFile:
            "The selected file is empty."
        case .sourceTooLarge(let bytes, let limit):
            "The selected file is \(bytes) bytes, above the \(limit)-byte import limit."
        case .sourceChangedDuringCopy(let expected, let actual):
            "The selected file changed while it was copied (\(actual) of \(expected) bytes); nothing was kept."
        case .copyFailed(let why):
            "Copying the selected file failed: \(why). Nothing was kept."
        case .stagingUnavailable(let why):
            "The protected import staging area is unavailable: \(why)."
        case .protectionNotApplied(let name):
            "“\(name)” could not be created with iOS file protection; nothing was kept."
        case .backupExclusionFailed(let why):
            "The import staging area could not be excluded from backup: \(why). Nothing was kept."
        case .damagedAudio(let why):
            "The audio file is damaged or cannot be read by AVFoundation: \(why)."
        case .noAudioTrack:
            "The file contains no audio track."
        case .emptyAudio:
            "The audio file contains no playable audio."
        case .durationUnavailable:
            "The audio duration could not be read."
        case .manifestUnreadable(let why):
            "The staged import manifest could not be read: \(why)."
        case .manifestWriteFailed(let why):
            "The staged import manifest could not be written: \(why)."
        case .unsupportedManifestVersion(let version):
            "The staged import manifest uses unsupported version \(version)."
        case .candidateNotFound(let id):
            "No staged import exists for candidate \(id.uuidString)."
        case .candidateAlreadyCommitted(let id):
            "Candidate \(id.uuidString) is committed and cannot be discarded."
        case .duplicateImport:
            "This audio matches an import that is already staged or queued (same SHA-256), so it was not copied again."
        case .stagedFileMissing:
            "The staged audio file is missing or is not a regular file."
        case .stagedFileSizeMismatch(let expected, let actual):
            "The staged audio file is \(actual) bytes; the manifest expects \(expected)."
        case .fingerprintMismatch:
            "The staged audio no longer matches its SHA-256 fingerprint."
        case .discardFailed(let why):
            "The staged import could not be discarded: \(why)."
        case .commitFailed(let why):
            "The staged import could not be committed: \(why)."
        case .cancelled:
            "This import was cancelled; no partial import was kept."
        }
    }
}

// MARK: - Formats / state

enum AudioImportFormat: String, Codable, Sendable, CaseIterable, Equatable {
    case m4a
    case mp3
    case wav

    init?(url: URL) {
        switch url.pathExtension.lowercased() {
        case "m4a": self = .m4a
        case "mp3": self = .mp3
        case "wav": self = .wav
        default: return nil
        }
    }

    var fileExtension: String { rawValue }
}

enum AudioImportState: String, Codable, Sendable, Equatable {
    case staged
    case committed
}

enum AudioImportDateSource: String, Codable, Sendable, Equatable {
    case sourceCreationDate
    case sourceMetadata
    case sourceModificationDate
    case importTime
}

// MARK: - Request / public results

struct AudioImportRequest: Sendable {
    let url: URL
    /// Display-only override. It is sanitized and never used in a path.
    let displayName: String?

    init(url: URL, displayName: String? = nil) {
        self.url = url
        self.displayName = displayName
    }
}

struct StagedAudioImport: Sendable, Equatable, Identifiable {
    let candidateID: UUID
    let sourceID: UUID
    let displayName: String
    let format: AudioImportFormat
    let stagedFileName: String
    let fileURL: URL
    let byteCount: Int64
    let sha256: String
    let durationSeconds: Double
    let suggestedDate: Date
    let suggestedDateSource: AudioImportDateSource
    /// Occurrence date confirmed in the import preview and written at
    /// commit time. Nil for a not-yet-committed candidate and for v1
    /// manifests written before C4 confirmation existed.
    let confirmedOccurrenceDate: Date?
    let importedAt: Date
    let state: AudioImportState

    var id: UUID { candidateID }

    /// The date a future queue should use: the confirmed occurrence date
    /// when present, otherwise the suggested date (legacy manifests).
    var occurrenceDate: Date { confirmedOccurrenceDate ?? suggestedDate }

    fileprivate init(manifest: AudioImportManifest, fileURL: URL) {
        self.candidateID = manifest.candidateID
        self.sourceID = manifest.sourceID
        self.displayName = AudioImportStore.sanitizedDisplayName(manifest.displayName)
        self.format = manifest.format
        self.stagedFileName = manifest.stagedFileName
        self.fileURL = fileURL
        self.byteCount = manifest.byteCount
        self.sha256 = manifest.sha256
        self.durationSeconds = manifest.durationSeconds
        self.suggestedDate = manifest.suggestedDate
        self.suggestedDateSource = manifest.suggestedDateSource
        self.confirmedOccurrenceDate = manifest.occurrenceDate
        self.importedAt = manifest.importedAt
        self.state = manifest.state
    }
}

struct AudioImportStageOutcome: Sendable {
    let request: AudioImportRequest
    let result: Result<StagedAudioImport, AudioImportError>

    var candidate: StagedAudioImport? {
        if case .success(let candidate) = result { return candidate }
        return nil
    }

    var error: AudioImportError? {
        if case .failure(let error) = result { return error }
        return nil
    }
}

struct AudioImportFailure: Sendable, Equatable {
    let candidateID: UUID?
    let displayName: String?
    let error: AudioImportError
}

struct AudioImportScanReport: Sendable, Equatable {
    let candidates: [StagedAudioImport]
    let failures: [AudioImportFailure]
}

// MARK: - Durable manifest

fileprivate struct AudioImportManifest: Codable, Equatable, Sendable {
    let version: Int
    let candidateID: UUID
    let sourceID: UUID
    let displayName: String
    let format: AudioImportFormat
    let stagedFileName: String
    let byteCount: Int64
    let sha256: String
    let durationSeconds: Double
    let suggestedDate: Date
    let suggestedDateSource: AudioImportDateSource
    /// Confirmed occurrence date, written only by a commit that carries
    /// an explicit date. Optional so v1 manifests written before C4
    /// confirmation (no such key) still decode; readers fall back to
    /// `suggestedDate` via `StagedAudioImport.occurrenceDate`.
    var occurrenceDate: Date?
    let importedAt: Date
    var state: AudioImportState
}

// MARK: - Store

/// Actor-isolated staging store. The actor is not `@MainActor`, so a call
/// from SwiftUI's `Task` performs the copy and AVFoundation validation off
/// the main actor. There is no work queue here: commit only marks a staged
/// original durable for a future C5 queue to adopt.
actor AudioImportStore {

    static let manifestVersion = 1
    static let manifestFileName = "manifest.json"
    static let maxManifestBytes = 64 * 1024
    static let copyChunkBytes = 1024 * 1024
    static let minimumAudioSeconds: Double = 0.01
    /// Hard stop for a single original. This is a safety bound, not a
    /// storage policy: C7 owns capacity warnings and cleanup.
    static let maxStagedBytes: Int64 = 4 * 1024 * 1024 * 1024

    static let defaultRootDirectory = URL.applicationSupportDirectory
        .appending(path: "HootzAudioImports", directoryHint: .isDirectory)

    private let root: URL

    init(root: URL = AudioImportStore.defaultRootDirectory) {
        self.root = root
    }

    // MARK: Staging

    /// Stages one user-selected file. Throws a typed `AudioImportError`
    /// (including `.cancelled`); on any failure only the candidate directory
    /// created by this call is removed, and the source is never modified.
    func stage(_ request: AudioImportRequest) async throws -> StagedAudioImport {
        try Self.checkCancellation()
        guard let format = AudioImportFormat(url: request.url) else {
            throw AudioImportError.unsupportedFormat(request.url.pathExtension.lowercased())
        }
        try prepareRoot()
        let displayName = Self.displayName(for: request)
        let candidateID = UUID()
        let sourceID = UUID()
        let candidateDirectory = self.candidateDirectory(for: candidateID)
        var keepCandidate = false
        var createdDirectory = false
        defer {
            if createdDirectory && !keepCandidate {
                try? FileManager.default.removeItem(at: candidateDirectory)
            }
        }
        do {
            try createCandidateDirectory(at: candidateDirectory)
            createdDirectory = true
            let stagedFileName = Self.stagedFileName(for: format)
            let stagedURL = candidateDirectory.appending(path: stagedFileName)
            let snapshot = try copyFromSource(request.url, to: stagedURL)
            let validation = try await Self.validateStagedAudio(at: stagedURL)
            // Deduplicate by SHA-256 under store ownership: the actor
            // scans every other staged/committed manifest, and no
            // suspension point follows before the manifest write below,
            // so identical bytes in one selection (or against an already
            // queued import) cannot stage twice. The defer above removes
            // only this candidate's directory on the duplicate path, and
            // the source is never touched.
            if let existing = existingCandidateID(
                matchingSHA256: snapshot.sha256,
                excluding: candidateID,
                states: [.staged, .committed]
            ) {
                throw AudioImportError.duplicateImport(existingCandidateID: existing)
            }
            let importedAt = Date()
            let suggestion = Self.suggestedDate(
                sourceCreation: snapshot.creationDate,
                metadata: validation.metadataDate,
                sourceModification: snapshot.modificationDate,
                now: importedAt
            )
            let manifest = AudioImportManifest(
                version: Self.manifestVersion,
                candidateID: candidateID,
                sourceID: sourceID,
                displayName: displayName,
                format: format,
                stagedFileName: stagedFileName,
                byteCount: snapshot.byteCount,
                sha256: snapshot.sha256,
                durationSeconds: validation.durationSeconds,
                suggestedDate: suggestion.date,
                suggestedDateSource: suggestion.source,
                occurrenceDate: nil,
                importedAt: importedAt,
                state: .staged
            )
            try Self.checkCancellation()
            try writeManifest(manifest, in: candidateDirectory)
            keepCandidate = true
            return StagedAudioImport(manifest: manifest, fileURL: stagedURL)
        } catch is CancellationError {
            throw AudioImportError.cancelled
        } catch let error as AudioImportError {
            throw error
        } catch {
            throw AudioImportError.copyFailed(error.localizedDescription)
        }
    }

    /// Stages several files independently. One failure never aborts the
    /// others; each item carries its own typed error. Cancellation marks the
    /// remaining items cancelled and removes each item's temporary directory.
    func stage(_ requests: [AudioImportRequest]) async -> [AudioImportStageOutcome] {
        var outcomes: [AudioImportStageOutcome] = []
        outcomes.reserveCapacity(requests.count)
        for request in requests {
            if Task.isCancelled {
                outcomes.append(AudioImportStageOutcome(request: request, result: .failure(.cancelled)))
                continue
            }
            do {
                let candidate = try await stage(request)
                outcomes.append(AudioImportStageOutcome(request: request, result: .success(candidate)))
            } catch is CancellationError {
                outcomes.append(AudioImportStageOutcome(request: request, result: .failure(.cancelled)))
            } catch let error as AudioImportError {
                outcomes.append(AudioImportStageOutcome(request: request, result: .failure(error)))
            } catch {
                outcomes.append(AudioImportStageOutcome(
                    request: request,
                    result: .failure(.copyFailed(error.localizedDescription))
                ))
            }
        }
        return outcomes
    }

    // MARK: Commit / adopt / discard

    /// Durably marks a staged candidate as committed. See
    /// `commit(candidateID:occurrenceDate:)`.
    func commit(candidateID: UUID) async throws -> StagedAudioImport {
        try await commit(candidateID: candidateID, occurrenceDate: nil)
    }

    /// Durably marks a staged candidate as committed, recording the
    /// occurrence date confirmed in the import preview (`nil` keeps any
    /// previously confirmed date, and legacy manifests keep falling back
    /// to their suggested date). Idempotent for the state transition:
    /// committing an already committed candidate returns it unchanged
    /// unless a different confirmed date is supplied, in which case only
    /// that date is updated. Before any manifest write the SHA-256 (and,
    /// on iOS, file protection) is re-verified, so a queue never adopts
    /// bytes that changed after staging, and a second committed candidate
    /// with the same SHA-256 is refused as a duplicate.
    func commit(candidateID: UUID, occurrenceDate: Date?) async throws -> StagedAudioImport {
        try Self.checkCancellation()
        try prepareRoot()
        var (candidate, manifest) = try loadCandidate(id: candidateID)
        if candidate.state == .committed {
            guard let occurrenceDate,
                  candidate.confirmedOccurrenceDate != occurrenceDate else {
                return candidate
            }
            try reverify(candidate)
            manifest.occurrenceDate = occurrenceDate
            do {
                try writeManifest(manifest, in: candidateDirectory(for: candidateID))
            } catch let error as AudioImportError {
                throw error
            } catch {
                throw AudioImportError.commitFailed(error.localizedDescription)
            }
            return StagedAudioImport(manifest: manifest, fileURL: candidate.fileURL)
        }
        try reverify(candidate)
        if let existing = existingCandidateID(
            matchingSHA256: candidate.sha256,
            excluding: candidateID,
            states: [.committed]
        ) {
            throw AudioImportError.duplicateImport(existingCandidateID: existing)
        }
        manifest.state = .committed
        if let occurrenceDate {
            manifest.occurrenceDate = occurrenceDate
        }
        do {
            try writeManifest(manifest, in: candidateDirectory(for: candidateID))
        } catch let error as AudioImportError {
            throw error
        } catch {
            throw AudioImportError.commitFailed(error.localizedDescription)
        }
        candidate = StagedAudioImport(manifest: manifest, fileURL: candidate.fileURL)
        return candidate
    }

    /// Recomputes the staged file's SHA-256 and (on iOS) re-checks its
    /// protection before a commit may write the manifest.
    private func reverify(_ candidate: StagedAudioImport) throws {
        let fingerprint: String
        do {
            fingerprint = try Self.sha256OfFile(at: candidate.fileURL)
        } catch let error as AudioImportError {
            throw error
        } catch {
            throw AudioImportError.commitFailed(error.localizedDescription)
        }
        guard fingerprint == candidate.sha256 else { throw AudioImportError.fingerprintMismatch }
        #if os(iOS)
        guard Self.isProtected(atPath: candidate.fileURL.path) else {
            throw AudioImportError.protectionNotApplied(candidate.stagedFileName)
        }
        #endif
    }

    /// First candidate in the given states whose manifest SHA-256
    /// matches, excluding `candidateID`; nil when none does. Unreadable
    /// manifests are skipped — they cannot prove a duplicate, and `scan`
    /// surfaces them separately. Callers invoke this from actor-isolated
    /// code with no suspension point before the following manifest
    /// write, so check-then-write is atomic under store ownership.
    private func existingCandidateID(
        matchingSHA256 sha256: String,
        excluding candidateID: UUID,
        states: [AudioImportState]
    ) -> UUID? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return nil
        }
        for entry in entries.sorted() {
            guard let id = UUID(uuidString: entry), id != candidateID else { continue }
            let directory = root.appending(path: entry, directoryHint: .isDirectory)
            guard let manifest = try? loadManifest(at: directory, id: id),
                  states.contains(manifest.state),
                  manifest.sha256 == sha256 else { continue }
            return id
        }
        return nil
    }

    /// Committed candidates for the future C5 queue. Read-only and
    /// idempotent: adopting never deletes or mutates the original, so a
    /// crash between adopt and enqueue is safe to replay.
    func adoptCommitted() async -> AudioImportScanReport {
        scan(state: .committed)
    }

    /// Currently staged (not yet committed) candidates.
    func stagedCandidates() async -> AudioImportScanReport {
        scan(state: .staged)
    }

    func candidate(candidateID: UUID) async throws -> StagedAudioImport {
        try prepareRoot()
        return try loadCandidate(id: candidateID).candidate
    }

    /// Removes a staged candidate and only its UUID directory. A committed
    /// candidate is refused: queued originals are not silently deleted.
    func discard(candidateID: UUID) async throws {
        try Self.checkCancellation()
        try prepareRoot()
        let (candidate, _) = try loadCandidate(id: candidateID)
        guard candidate.state == .staged else {
            throw AudioImportError.candidateAlreadyCommitted(candidateID)
        }
        do {
            try FileManager.default.removeItem(at: candidateDirectory(for: candidateID))
        } catch {
            throw AudioImportError.discardFailed(error.localizedDescription)
        }
    }

    // MARK: Scanning

    private func scan(state: AudioImportState) -> AudioImportScanReport {
        var candidates: [StagedAudioImport] = []
        var failures: [AudioImportFailure] = []
        do {
            try prepareRoot()
            let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
            for entry in entries {
                guard let id = UUID(uuidString: entry) else { continue }
                let directory = root.appending(path: entry, directoryHint: .isDirectory)
                do {
                    let (candidate, _) = try loadCandidate(at: directory, id: id)
                    if candidate.state == state { candidates.append(candidate) }
                } catch let error as AudioImportError {
                    failures.append(AudioImportFailure(candidateID: id, displayName: nil, error: error))
                } catch {
                    failures.append(AudioImportFailure(
                        candidateID: id, displayName: nil,
                        error: .manifestUnreadable(error.localizedDescription)
                    ))
                }
            }
        } catch let error as AudioImportError {
            failures.append(AudioImportFailure(candidateID: nil, displayName: nil, error: error))
        } catch {
            failures.append(AudioImportFailure(
                candidateID: nil, displayName: nil,
                error: .stagingUnavailable(error.localizedDescription)
            ))
        }
        candidates.sort {
            if $0.importedAt == $1.importedAt { return $0.candidateID.uuidString < $1.candidateID.uuidString }
            return $0.importedAt < $1.importedAt
        }
        return AudioImportScanReport(candidates: candidates, failures: failures)
    }

    // MARK: Orphan cleanup

    /// Removes only candidate directories that never reached a durable
    /// manifest (a process termination/crash between directory creation and
    /// the manifest write). Those have no manifest, no candidate record and no
    /// owner, so no preview/store API can ever discard them; without this they
    /// would stay invisible on disk forever. A directory with a manifest is
    /// never touched here, even if its manifest is currently unreadable
    /// (locked protection / transient I/O is surfaced by `scan`, not deleted),
    /// and the age bound prevents racing a stage operation that is still
    /// running in another store instance. Returns the number removed.
    @discardableResult
    func sweepOrphanStagingDirectories(
        olderThan minimumAge: TimeInterval,
        now: Date = Date()
    ) -> Int {
        guard minimumAge >= 0,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else {
            return 0
        }
        let manager = FileManager.default
        var removed = 0
        for entry in entries {
            guard let id = UUID(uuidString: entry) else { continue }
            let directory = candidateDirectory(for: id)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let manifestURL = directory.appending(path: Self.manifestFileName)
            guard !manager.fileExists(atPath: manifestURL.path) else { continue }
            guard let attributes = try? manager.attributesOfItem(atPath: directory.path),
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) >= minimumAge else { continue }
            do {
                try manager.removeItem(at: directory)
                removed += 1
            } catch {
                continue
            }
        }
        return removed
    }

    /// Deletes one retired candidate directory (its job was explicitly
    /// deleted). Callers must verify no remaining queue job still references
    /// the candidate before calling; a missing directory is a no-op.
    @discardableResult
    func removeRetiredCandidateDirectory(candidateID: UUID) -> Bool {
        let directory = candidateDirectory(for: candidateID)
        guard FileManager.default.fileExists(atPath: directory.path) else { return true }
        do {
            try FileManager.default.removeItem(at: directory)
            return true
        } catch {
            return false
        }
    }

    // MARK: Directory / manifest helpers

    private struct SourceSnapshot: Sendable {
        let byteCount: Int64
        let creationDate: Date?
        let modificationDate: Date?
        let sha256: String
    }

    private func prepareRoot() throws {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw AudioImportError.stagingUnavailable(error.localizedDescription)
        }
        // Directory protection is defense in depth; every file created below
        // is protected and verified individually before it receives bytes.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path
        )
        try Self.excludeFromBackup(root)
    }

    private func createCandidateDirectory(at directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            throw AudioImportError.stagingUnavailable(error.localizedDescription)
        }
        do {
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path
            )
            try Self.excludeFromBackup(directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func candidateDirectory(for id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func loadManifest(at directory: URL, id: UUID) throws -> AudioImportManifest {
        let url = directory.appending(path: Self.manifestFileName)
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw AudioImportError.manifestUnreadable(error.localizedDescription)
        }
        guard let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0, size <= Self.maxManifestBytes else {
            throw AudioImportError.manifestUnreadable("the manifest is empty or too large")
        }
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw AudioImportError.manifestUnreadable(error.localizedDescription) }
        let manifest: AudioImportManifest
        do { manifest = try JSONDecoder().decode(AudioImportManifest.self, from: data) }
        catch { throw AudioImportError.manifestUnreadable(error.localizedDescription) }
        guard manifest.version == Self.manifestVersion else {
            throw AudioImportError.unsupportedManifestVersion(manifest.version)
        }
        guard manifest.candidateID == id else {
            throw AudioImportError.manifestUnreadable("the candidate ID does not match its directory")
        }
        guard manifest.stagedFileName == Self.stagedFileName(for: manifest.format) else {
            throw AudioImportError.manifestUnreadable("the staged file name is not canonical")
        }
        guard manifest.byteCount > 0 else {
            throw AudioImportError.manifestUnreadable("the byte count is not positive")
        }
        guard manifest.sha256.count == 64,
              manifest.sha256 == manifest.sha256.lowercased(),
              manifest.sha256.allSatisfy({ $0.isHexDigit }) else {
            throw AudioImportError.manifestUnreadable("the SHA-256 is malformed")
        }
        guard manifest.durationSeconds.isFinite, manifest.durationSeconds > 0 else {
            throw AudioImportError.manifestUnreadable("the duration is not positive")
        }
        return manifest
    }

    private func loadCandidate(id: UUID) throws -> (candidate: StagedAudioImport, manifest: AudioImportManifest) {
        let directory = candidateDirectory(for: id)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw AudioImportError.candidateNotFound(id)
        }
        return try loadCandidate(at: directory, id: id)
    }

    private func loadCandidate(
        at directory: URL, id: UUID
    ) throws -> (candidate: StagedAudioImport, manifest: AudioImportManifest) {
        let manifest = try loadManifest(at: directory, id: id)
        let fileURL = directory.appending(path: manifest.stagedFileName)
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        } catch {
            throw AudioImportError.stagedFileMissing
        }
        guard (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw AudioImportError.stagedFileMissing
        }
        guard size == manifest.byteCount else {
            throw AudioImportError.stagedFileSizeMismatch(expected: manifest.byteCount, actual: size)
        }
        return (StagedAudioImport(manifest: manifest, fileURL: fileURL), manifest)
    }

    private func writeManifest(_ manifest: AudioImportManifest, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do { data = try encoder.encode(manifest) }
        catch { throw AudioImportError.manifestWriteFailed(error.localizedDescription) }
        guard let decoded = try? JSONDecoder().decode(AudioImportManifest.self, from: data),
              decoded == manifest else {
            throw AudioImportError.manifestWriteFailed("round-trip verification failed")
        }
        let url = directory.appending(path: Self.manifestFileName)
        do {
            try data.write(to: url, options: [.atomic])
            #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path
            )
            guard Self.isProtected(atPath: url.path) else {
                throw AudioImportError.protectionNotApplied(url.lastPathComponent)
            }
            #endif
            try Self.excludeFromBackup(url)
            let handle = try FileHandle(forUpdating: url)
            do {
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        } catch let error as AudioImportError {
            throw error
        } catch {
            throw AudioImportError.manifestWriteFailed(error.localizedDescription)
        }
    }

    // MARK: Source access / copy

    private func copyFromSource(_ sourceURL: URL, to destinationURL: URL) throws -> SourceSnapshot {
        let didStart = sourceURL.startAccessingSecurityScopedResource()
        defer { if didStart { sourceURL.stopAccessingSecurityScopedResource() } }

        var coordinationError: NSError?
        var snapshot: SourceSnapshot?
        var failure: AudioImportError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { url in
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
                    throw AudioImportError.notARegularFile
                }
                guard let size = (attributes[.size] as? NSNumber)?.int64Value else {
                    throw AudioImportError.unreadableSource("the file size is unavailable")
                }
                guard size > 0 else { throw AudioImportError.emptySourceFile }
                guard size <= Self.maxStagedBytes else {
                    throw AudioImportError.sourceTooLarge(size, limit: Self.maxStagedBytes)
                }
                let digest = try self.copyBytes(
                    from: url, to: destinationURL, expectedByteCount: size
                )
                snapshot = SourceSnapshot(
                    byteCount: size,
                    creationDate: attributes[.creationDate] as? Date,
                    modificationDate: attributes[.modificationDate] as? Date,
                    sha256: digest
                )
            } catch let error as AudioImportError {
                failure = error
            } catch {
                failure = .copyFailed(error.localizedDescription)
            }
        }
        if let coordinationError {
            throw AudioImportError.coordinationFailed(coordinationError.localizedDescription)
        }
        if let failure { throw failure }
        guard let snapshot else {
            throw AudioImportError.copyFailed("the file provider did not return the selected file")
        }
        return snapshot
    }

    private func copyBytes(
        from sourceURL: URL, to destinationURL: URL, expectedByteCount: Int64
    ) throws -> String {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: sourceURL) }
        catch { throw AudioImportError.unreadableSource(error.localizedDescription) }
        defer { try? input.close() }
        let output = try createProtectedFile(at: destinationURL)
        var outputClosed = false
        defer { if !outputClosed { try? output.close() } }

        var hasher = SHA256()
        var copied: Int64 = 0
        while true {
            try Self.checkCancellation()
            let chunk: Data?
            do { chunk = try input.read(upToCount: Self.copyChunkBytes) }
            catch { throw AudioImportError.unreadableSource(error.localizedDescription) }
            guard let chunk, !chunk.isEmpty else { break }
            try Self.checkCancellation()
            do { try output.write(contentsOf: chunk) }
            catch { throw AudioImportError.copyFailed(error.localizedDescription) }
            hasher.update(data: chunk)
            copied += Int64(chunk.count)
            guard copied <= Self.maxStagedBytes else {
                throw AudioImportError.sourceTooLarge(copied, limit: Self.maxStagedBytes)
            }
        }
        guard copied == expectedByteCount else {
            throw AudioImportError.sourceChangedDuringCopy(expected: expectedByteCount, actual: copied)
        }
        do {
            try output.synchronize()
            try output.close()
            outputClosed = true
        } catch {
            throw AudioImportError.copyFailed(error.localizedDescription)
        }
        #if os(iOS)
        // Best-effort at-rest upgrade; the file was verified as
        // `.completeUnlessOpen` before any bytes were written.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: destinationURL.path
        )
        guard Self.isProtected(atPath: destinationURL.path) else {
            throw AudioImportError.protectionNotApplied(destinationURL.lastPathComponent)
        }
        #endif
        return Self.hex(hasher.finalize())
    }

    private func createProtectedFile(at url: URL) throws -> FileHandle {
        let descriptor = url.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        }
        guard descriptor >= 0 else {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            throw AudioImportError.copyFailed(error.localizedDescription)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path
            )
            guard Self.appliedProtectionRawValue(atPath: url.path)
                == FileProtectionType.completeUnlessOpen.rawValue else {
                throw AudioImportError.protectionNotApplied(url.lastPathComponent)
            }
            #endif
            try Self.excludeFromBackup(url)
            return handle
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    // MARK: Validation / metadata

    private struct Validation: Sendable {
        let durationSeconds: Double
        let metadataDate: Date?
    }

    private static func validateStagedAudio(at url: URL) async throws -> Validation {
        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        do {
            let isPlayable = try await asset.load(.isPlayable)
            guard isPlayable else {
                throw AudioImportError.damagedAudio("AVFoundation reports the file is not playable")
            }
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard !audioTracks.isEmpty else { throw AudioImportError.noAudioTrack }
            let duration = try await asset.load(.duration)
            guard duration.isValid, duration.isNumeric else {
                throw AudioImportError.durationUnavailable
            }
            let seconds = duration.seconds
            guard seconds.isFinite, seconds > 0 else { throw AudioImportError.emptyAudio }
            guard seconds >= Self.minimumAudioSeconds else { throw AudioImportError.emptyAudio }
            let metadataDate = await metadataCreationDate(from: asset)
            return Validation(durationSeconds: seconds, metadataDate: metadataDate)
        } catch is CancellationError {
            throw AudioImportError.cancelled
        } catch let error as AudioImportError {
            throw error
        } catch {
            throw AudioImportError.damagedAudio(error.localizedDescription)
        }
    }

    private static func metadataCreationDate(from asset: AVAsset) async -> Date? {
        guard let commonMetadata = try? await asset.load(.commonMetadata) else { return nil }
        for item in commonMetadata where item.commonKey == .commonKeyCreationDate {
            if let date = try? await item.load(.dateValue) { return date }
            if let string = try? await item.load(.stringValue) {
                if let date = parseMetadataDate(string) { return date }
            }
        }
        return nil
    }

    private static func parseMetadataDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }

    private static func suggestedDate(
        sourceCreation: Date?,
        metadata: Date?,
        sourceModification: Date?,
        now: Date
    ) -> (date: Date, source: AudioImportDateSource) {
        if let date = sourceCreation, isSensible(date, now: now) {
            return (date, .sourceCreationDate)
        }
        if let date = metadata, isSensible(date, now: now) {
            return (date, .sourceMetadata)
        }
        if let date = sourceModification, isSensible(date, now: now) {
            return (date, .sourceModificationDate)
        }
        return (now, .importTime)
    }

    private static func isSensible(_ date: Date, now: Date) -> Bool {
        date >= Date(timeIntervalSince1970: 0) && date <= now.addingTimeInterval(24 * 60 * 60)
    }

    // MARK: Names

    static func stagedFileName(for format: AudioImportFormat) -> String {
        "audio.\(format.fileExtension)"
    }

    private static func displayName(for request: AudioImportRequest) -> String {
        let provided = request.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = provided.isEmpty ? request.url.lastPathComponent : provided
        return sanitizedDisplayName(raw)
    }

    /// Display only. Control characters are removed, whitespace trimmed and
    /// the result capped; it is never hashed into or appended to a path.
    static func sanitizedDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = String(trimmed.filter { character in
            !character.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        })
        guard !cleaned.isEmpty else { return "Imported Audio" }
        return String(cleaned.prefix(200))
    }

    // MARK: Protection / backup / hashing

    private static func isProtected(atPath path: String) -> Bool {
        guard let raw = appliedProtectionRawValue(atPath: path) else { return false }
        return raw == FileProtectionType.complete.rawValue
            || raw == FileProtectionType.completeUnlessOpen.rawValue
    }

    static func appliedProtectionRawValue(atPath path: String) -> String? {
        guard let raw = (try? FileManager.default.attributesOfItem(atPath: path))?[.protectionKey] else {
            return nil
        }
        if let type = raw as? FileProtectionType { return type.rawValue }
        if let string = raw as? String { return string }
        return nil
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do { try mutableURL.setResourceValues(values) }
        catch { throw AudioImportError.backupExclusionFailed(error.localizedDescription) }
    }

    private static func checkCancellation() throws {
        if Task.isCancelled { throw AudioImportError.cancelled }
    }

    private static func sha256OfFile(at url: URL) throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw AudioImportError.commitFailed(error.localizedDescription) }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Self.checkCancellation()
            let chunk: Data?
            do { chunk = try handle.read(upToCount: Self.copyChunkBytes) }
            catch { throw AudioImportError.commitFailed(error.localizedDescription) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Self.hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", Int($0)) }.joined()
    }
}

// MARK: - Synthetic self-check

/// Focused synthetic check, in its own root and cleaning up only what it
/// created. Not wired into any app entrypoint. Uses a valid PCM WAV because
/// M4A/MP3 synthesis requires AVAssetWriter; real Voice Memos / MP3 / M4A
/// files still need Mac or device verification.
enum AudioImportStoreSelfTest {

    enum SelfTestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self { case .failed(let message): "AudioImportStore self-check failed: \(message)" }
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw SelfTestError.failed(message) }
    }

    static func run(root: URL) async throws {
        let ownRoot = root.appending(path: "audio-import-selftest-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sources = ownRoot.appending(path: "sources", directoryHint: .isDirectory)
        let storeRoot = ownRoot.appending(path: "store", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ownRoot) }

        // Extension recognition is case-insensitive; the display name is not
        // consulted, and an unknown extension is refused.
        try expect(AudioImportFormat(url: URL(fileURLWithPath: "clip.M4A")) == .m4a,
                   "uppercase M4A must be recognized")
        try expect(AudioImportFormat(url: URL(fileURLWithPath: "clip.mp3")) == .mp3,
                   "MP3 must be recognized")
        try expect(AudioImportFormat(url: URL(fileURLWithPath: "clip.WaV")) == .wav,
                   "mixed-case WAV must be recognized")
        try expect(AudioImportFormat(url: URL(fileURLWithPath: "clip.aac")) == nil,
                   "AAC must not be claimed as a supported import")

        let goodURL = sources.appending(path: "Voice Memo 2026-12-15.wav")
        let goodData = syntheticWAV(frameCount: 16_000)
        try goodData.write(to: goodURL)
        let store = AudioImportStore(root: storeRoot)

        let candidate = try await store.stage(
            AudioImportRequest(url: goodURL, displayName: "Voice Memo 2026-12-15.wav")
        )
        try expect(candidate.candidateID != candidate.sourceID, "candidate and source IDs must be distinct")
        try expect(candidate.format == .wav, "WAV must be recognized")
        try expect(candidate.stagedFileName == "audio.wav", "the staged name must be fixed from the format")
        try expect(candidate.fileURL.lastPathComponent == "audio.wav", "the staged file must use the fixed name")
        try expect(candidate.fileURL.path.contains(candidate.candidateID.uuidString),
                   "the candidate path must be rooted at its UUID")
        try expect(!candidate.fileURL.path.contains(candidate.displayName),
                   "the display name must never be used in a path")
        try expect(candidate.sha256.count == 64 && candidate.sha256.allSatisfy({ $0.isHexDigit }),
                   "the SHA-256 must be 64 hex characters")
        let expectedSHA = SHA256.hash(data: goodData)
            .map { String(format: "%02x", Int($0)) }
            .joined()
        try expect(candidate.sha256 == expectedSHA,
                   "the staged SHA-256 must match an independent hash of the source bytes")
        try expect(abs(candidate.durationSeconds - 1.0) < 0.1, "a one-second WAV must validate near 1 second")
        try expect(candidate.state == .staged, "a new candidate must be staged")
        let sourceAfterStaging = try Data(contentsOf: goodURL)
        try expect(sourceAfterStaging == goodData, "the source must not be modified")
        let manifestURL = candidate.fileURL.deletingLastPathComponent()
            .appending(path: AudioImportStore.manifestFileName)
        try expect(FileManager.default.fileExists(atPath: manifestURL.path), "the manifest must be durable")

        // The same bytes under a different name must be refused as a
        // duplicate (SHA-256 match against the staged candidate above),
        // and the original staged candidate must be untouched.
        let duplicateURL = sources.appending(path: "duplicate-copy.wav")
        try goodData.write(to: duplicateURL)
        do {
            _ = try await store.stage(AudioImportRequest(url: duplicateURL))
            throw SelfTestError.failed("staging identical bytes twice must be refused as a duplicate")
        } catch let error as AudioImportError {
            guard case .duplicateImport = error else {
                throw SelfTestError.failed("identical bytes must fail with duplicateImport")
            }
        }
        let stillStagedCandidate = try await store.candidate(candidateID: candidate.candidateID)
        try expect(stillStagedCandidate.state == .staged,
                   "a refused duplicate must not disturb the original staged candidate")
        try expect(stillStagedCandidate.confirmedOccurrenceDate == nil,
                   "a staged candidate must have no confirmed occurrence date yet")
        try expect(stillStagedCandidate.occurrenceDate == stillStagedCandidate.suggestedDate,
                   "an unconfirmed candidate must fall back to the suggested date")

        let confirmedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let committed = try await store.commit(
            candidateID: candidate.candidateID,
            occurrenceDate: confirmedDate
        )
        try expect(committed.confirmedOccurrenceDate == confirmedDate,
                   "commit must persist the confirmed occurrence date")
        try expect(committed.occurrenceDate == confirmedDate,
                   "occurrenceDate must prefer the confirmed date")
        try expect(committed.state == .committed, "commit must mark the candidate committed")
        let adopted = await store.adoptCommitted()
        try expect(adopted.candidates.contains { $0.candidateID == candidate.candidateID },
                   "a committed candidate must be adoptable")
        let stillStaged = await store.stagedCandidates()
        try expect(!stillStaged.candidates.contains { $0.candidateID == candidate.candidateID },
                   "a committed candidate must not appear as staged")
        do {
            try await store.discard(candidateID: candidate.candidateID)
            throw SelfTestError.failed("discarding a committed candidate must be refused")
        } catch let error as AudioImportError {
            guard case .candidateAlreadyCommitted = error else {
                throw SelfTestError.failed("committed discard must fail with candidateAlreadyCommitted")
            }
        }

        // A v1 manifest written before C4 confirmation existed has no
        // occurrenceDate key; it must still decode, keep its committed
        // state, and fall back to the suggested date. Strip the key from
        // the committed candidate's manifest and read it back.
        do {
            let raw = try Data(contentsOf: manifestURL)
            guard var object = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                throw SelfTestError.failed("the manifest must be a JSON object")
            }
            object.removeValue(forKey: "occurrenceDate")
            let stripped = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try stripped.write(to: manifestURL)
            let legacy = try await store.candidate(candidateID: candidate.candidateID)
            try expect(legacy.state == .committed, "a legacy manifest must keep its committed state")
            try expect(legacy.confirmedOccurrenceDate == nil,
                       "a legacy manifest must have no confirmed occurrence date")
            try expect(legacy.occurrenceDate == legacy.suggestedDate,
                       "a legacy manifest must fall back to the suggested date")
        }

        let discardURL = sources.appending(path: "discard.wav")
        try syntheticWAV(frameCount: 8_000).write(to: discardURL)
        let discardCandidate = try await store.stage(AudioImportRequest(url: discardURL))
        try await store.discard(candidateID: discardCandidate.candidateID)
        do {
            _ = try await store.candidate(candidateID: discardCandidate.candidateID)
            throw SelfTestError.failed("a discarded candidate must no longer exist")
        } catch let error as AudioImportError {
            guard case .candidateNotFound = error else {
                throw SelfTestError.failed("discarded lookup must fail with candidateNotFound")
            }
        }

        let textURL = sources.appending(path: "notes.txt")
        try Data("not audio".utf8).write(to: textURL)
        do {
            _ = try await store.stage(AudioImportRequest(url: textURL))
            throw SelfTestError.failed("an unsupported extension must be rejected")
        } catch let error as AudioImportError {
            guard case .unsupportedFormat = error else {
                throw SelfTestError.failed("unsupported extension must fail with unsupportedFormat")
            }
        }

        let emptyURL = sources.appending(path: "empty.wav")
        try syntheticWAV(frameCount: 0).write(to: emptyURL)
        do {
            _ = try await store.stage(AudioImportRequest(url: emptyURL))
            throw SelfTestError.failed("an empty WAV must be rejected")
        } catch let error as AudioImportError {
            switch error {
            case .emptyAudio, .damagedAudio, .durationUnavailable: break
            default: throw SelfTestError.failed("empty WAV must fail as empty/damaged audio")
            }
        }

        let damagedURL = sources.appending(path: "damaged.wav")
        try Data("this is not a wave file".utf8).write(to: damagedURL)
        do {
            _ = try await store.stage(AudioImportRequest(url: damagedURL))
            throw SelfTestError.failed("a damaged WAV must be rejected")
        } catch let error as AudioImportError {
            switch error {
            case .damagedAudio, .noAudioTrack, .durationUnavailable: break
            default: throw SelfTestError.failed("damaged WAV must fail as damaged audio")
            }
        }
    }

    private static func syntheticWAV(frameCount: Int) -> Data {
        let sampleRate = 16_000
        let bytesPerSample = 2
        let dataBytes = frameCount * bytesPerSample
        var data = Data()
        func appendASCII(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func appendUInt32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func appendUInt16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendUInt32(UInt32(36 + dataBytes))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32(16)
        appendUInt16(1)
        appendUInt16(1)
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * bytesPerSample))
        appendUInt16(UInt16(bytesPerSample))
        appendUInt16(16)
        appendASCII("data")
        appendUInt32(UInt32(dataBytes))
        data.append(Data(count: dataBytes))
        return data
    }
}
