import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Matches the `#if HOOTZ_PRIVACY` wiring in HootzRootView and the
// `mergeRestoredLibrary(_:)` bridge in Gate1Sections. XcodeGen builds always
// define HOOTZ_PRIVACY; legacy direct-swiftc builds that compile HootzRootView
// without it compile this file out cleanly.
#if HOOTZ_PRIVACY

// Text-only, passphrase-encrypted portable library backup and conservative
// merge restore (Gate 5, S2).
//
// Scope of this first workflow:
// - Included records: meetings (transcripts, manual edits, confirmed and
//   suggested tasks, pins, folders, confirmed links, speaker naming, summaries,
//   recaps attached to records), notes (with their links), memory facts, and
//   historical Ask chat sessions (including turns whose citations are kept
//   stale because a source was deleted or edited).
// - Deliberately excluded: raw audio, unfinished recordings/transcription
//   jobs, model weights and app/device settings. Confirmed tasks travel inside
//   their MeetingRecord.actionItems; no .task or .audio archive entries are
//   written or accepted.
// - Protection: LibraryArchive format v2 with ONLY the local portable
//   passphrase slot (`passphraseFallback`). No passkey PRF, synced iCloud
//   Keychain recovery item, Hootz account, CloudKit container or entitlement is
//   involved or claimed. The encrypted file is handed to the system Files
//   exporter, so the user chooses On My iPhone, iCloud Drive or another Files
//   provider. Portability is the file plus the passphrase, not an Apple ID.
// - Export: device-owner check (PrivacyPurpose.backup), one snapshot read on
//   the main actor from the probe's exposed record lists, validation, JSON
//   encoding and passphrase encryption off the main actor, then a second grant
//   + active-scene check immediately before the system exporter is presented.
// - Restore: device-owner check (PrivacyPurpose.restore), streamed decode and
//   full validation off the main actor into a value snapshot, grant +
//   active-scene check, explicit user confirmation, another grant check
//   immediately before calling the store bridge `mergeRestoredLibrary(_:)`.
//   The bridge owns atomic, conservative adoption (new records only; conflicts
//   reject the whole merge; existing records are never replaced or deleted).
//   This file never calls a delete, replace or direct store mutation API.
// - Memory: the archive limits cap plaintext at 48 MiB, a single record at
//   16 MiB and the archive at 64 MiB; decode streams from disk through
//   LibraryArchive's bounded reader before materializing validated records.

// MARK: - Snapshot model shared with the store bridge

struct LibraryTransferCounts: Equatable, Sendable {
    let meetings: Int
    let notes: Int
    let facts: Int
    let chatSessions: Int

    var total: Int { meetings + notes + facts + chatSessions }
}

/// Value snapshot handed to `SpeechProbe.mergeRestoredLibrary(_:)` and read
/// once from `probe.meetings`, `probe.notes`, `probe.facts` and
/// `probe.chatSessions` for backup. Fields are the live record types verbatim
/// so user edits, stabilised IDs and historical chat turns survive unchanged.
struct LibraryTransferSnapshot: Sendable {
    var meetings: [MeetingRecord]
    var notes: [NoteRecord]
    var facts: [MemoryFact]
    var chatSessions: [ChatSession]

    var counts: LibraryTransferCounts {
        LibraryTransferCounts(
            meetings: meetings.count,
            notes: notes.count,
            facts: facts.count,
            chatSessions: chatSessions.count
        )
    }
}

enum LibraryTransferError: LocalizedError, Equatable, Sendable {
    case emptyPassphrase
    case passphraseTooShort(minimumCharacters: Int)
    case passphraseTooLong
    case passphraseMismatch
    case nothingToBackUp
    case recordEncodeFailed
    case archive(LibraryArchiveError)
    case unsupportedEntryKind(ArchiveEntryKind)
    case recordDecodeFailed(ArchiveEntryKind)
    case recordIdentityMismatch(ArchiveEntryKind)
    case duplicateRecordID(ArchiveEntryKind)
    case duplicateTurnID
    case meetingLinksToSelf
    case linkedMeetingMissing
    case duplicateMeetingLink
    case noteLinksToSelf
    case noteLinkMissing
    case duplicateNoteLink
    case factSourceMissing
    case unreadableBackup
    case unwritableBackup
    case emptyBackup
    case authenticationRequired

    var errorDescription: String? {
        switch self {
        case .emptyPassphrase:
            return "Enter a passphrase."
        case .passphraseTooShort(let minimumCharacters):
            return "Use a passphrase of at least \(minimumCharacters) characters."
        case .passphraseTooLong:
            return "That passphrase is too long."
        case .passphraseMismatch:
            return "The passphrases do not match."
        case .nothingToBackUp:
            return "There is nothing to back up yet."
        case .recordEncodeFailed:
            return "A library record could not be prepared for backup."
        case .archive(let error):
            return error.errorDescription ?? "The backup could not be processed."
        case .unsupportedEntryKind(let kind):
            return "This backup contains \(kind.directory) entries, which this text-only backup cannot restore."
        case .recordDecodeFailed(let kind):
            return "The backup contains a \(kind.directory) record that could not be read."
        case .recordIdentityMismatch(let kind):
            return "The backup contains a \(kind.directory) record whose identity does not match its entry."
        case .duplicateRecordID(let kind):
            return "The backup contains a duplicate \(kind.directory) record identifier."
        case .duplicateTurnID:
            return "The backup contains a duplicate chat turn identifier."
        case .meetingLinksToSelf:
            return "The backup contains a meeting linked to itself."
        case .linkedMeetingMissing:
            return "The backup contains a meeting link to a meeting that is not in the backup."
        case .duplicateMeetingLink:
            return "The backup contains a duplicate meeting link."
        case .noteLinksToSelf:
            return "The backup contains a note linked to itself."
        case .noteLinkMissing:
            return "The backup contains a note link to a record that is not in the backup."
        case .duplicateNoteLink:
            return "The backup contains a duplicate note link."
        case .factSourceMissing:
            return "The backup contains a memory fact whose source record is missing from the backup."
        case .unreadableBackup:
            return "The backup file could not be read."
        case .unwritableBackup:
            return "The encrypted backup could not be written to temporary storage."
        case .emptyBackup:
            return "This backup contains no library records to restore."
        case .authenticationRequired:
            return "Authentication expired. Nothing was changed. Please try again."
        }
    }
}

// MARK: - Archive codec and validation

enum LibraryTransferArchive {
    /// Exported UTI declared in Info.plist (UTExportedTypeDeclarations).
    static let contentType = UTType(exportedAs: "com.hootz.library-backup", conformingTo: .data)
    static let fileExtension = "hootzbackup"

    static let minimumPassphraseCharacters = 8
    static let maximumPassphraseUTF8Bytes = LibraryArchive.maximumPassphraseBytes

    /// Bounded text-only archive. 48 MiB plaintext + framing fits well under
    /// the 64 MiB archive ceiling, and decode refuses anything larger before
    /// allocating plaintext entries.
    static let limits = ArchiveLimits(
        maximumArchiveBytes: 64 * 1024 * 1024,
        maximumManifestBytes: 4 * 1024 * 1024,
        maximumEntryBytes: 16 * 1024 * 1024,
        maximumTotalPlaintextBytes: 48 * 1024 * 1024,
        maximumEntryCount: 20_000,
        chunkSize: 1024 * 1024,
        minimumKDFIterations: 100_000,
        maximumKDFIterations: 2_000_000
    )

    static var maximumPlaintextMegabytes: Int {
        limits.maximumTotalPlaintextBytes / (1024 * 1024)
    }

    // MARK: Passphrase policy

    /// New backups require a non-blank passphrase of at least eight characters
    /// and an identical confirmation field. The exact UTF-8 bytes (including
    /// leading/trailing spaces and case) are the key material; nothing is
    /// trimmed or normalized.
    static func validateNewPassphrase(_ passphrase: String, confirmation: String) throws {
        if passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LibraryTransferError.emptyPassphrase
        }
        if passphrase != confirmation {
            throw LibraryTransferError.passphraseMismatch
        }
        if passphrase.count < minimumPassphraseCharacters {
            throw LibraryTransferError.passphraseTooShort(minimumCharacters: minimumPassphraseCharacters)
        }
        if passphrase.utf8.count > maximumPassphraseUTF8Bytes {
            throw LibraryTransferError.passphraseTooLong
        }
    }

    /// Existing backups need only the exact non-empty passphrase; the
    /// confirmation field is for creating new backups.
    static func validateExistingPassphrase(_ passphrase: String) throws {
        if passphrase.isEmpty {
            throw LibraryTransferError.emptyPassphrase
        }
        if passphrase.utf8.count > maximumPassphraseUTF8Bytes {
            throw LibraryTransferError.passphraseTooLong
        }
    }

    // MARK: Snapshot <-> archive entries

    /// Encodes every record as canonical sorted-key JSON under its ArchiveEntry
    /// kind and stable UUID. Enforces the plaintext ceiling while building so
    /// an oversized library fails before a large payload set is materialized.
    static func contents(from snapshot: LibraryTransferSnapshot) throws -> ArchiveContents {
        try validate(snapshot)
        guard snapshot.counts.total <= limits.maximumEntryCount else {
            throw LibraryTransferError.archive(.tooManyEntries)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .deferredToDate

        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(snapshot.counts.total)
        var totalPayloadBytes = 0

        func append<T: Encodable>(_ kind: ArchiveEntryKind, id: UUID, value: T) throws {
            let payload: Data
            do {
                payload = try encoder.encode(value)
            } catch {
                throw LibraryTransferError.recordEncodeFailed
            }
            guard payload.count <= limits.maximumEntryBytes else {
                throw LibraryTransferError.archive(.oversizedEntry)
            }
            guard payload.count <= limits.maximumTotalPlaintextBytes - totalPayloadBytes else {
                throw LibraryTransferError.archive(.oversizedArchive)
            }
            totalPayloadBytes += payload.count
            entries.append(ArchiveEntry(kind: kind, id: id, payload: payload))
        }

        for meeting in snapshot.meetings {
            try append(.meeting, id: meeting.id, value: meeting)
        }
        for note in snapshot.notes {
            try append(.note, id: note.id, value: note)
        }
        for fact in snapshot.facts {
            try append(.fact, id: fact.id, value: fact)
        }
        for session in snapshot.chatSessions {
            try append(.chat, id: session.id, value: session)
        }
        return ArchiveContents(entries: entries)
    }

    /// Decodes validated entries back into a snapshot and checks record
    /// identities and references. Audio/task entries are rejected: this
    /// workflow never writes them and cannot safely adopt them.
    static func snapshot(from contents: ArchiveContents) throws -> LibraryTransferSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate

        var meetings: [MeetingRecord] = []
        var notes: [NoteRecord] = []
        var facts: [MemoryFact] = []
        var chatSessions: [ChatSession] = []
        meetings.reserveCapacity(min(contents.entries.count, 1024))
        notes.reserveCapacity(min(contents.entries.count, 1024))
        facts.reserveCapacity(min(contents.entries.count, 1024))
        chatSessions.reserveCapacity(min(contents.entries.count, 1024))

        for entry in contents.entries {
            switch entry.kind {
            case .meeting:
                let record: MeetingRecord
                do {
                    record = try decoder.decode(MeetingRecord.self, from: entry.payload)
                } catch {
                    throw LibraryTransferError.recordDecodeFailed(.meeting)
                }
                guard record.id == entry.id else {
                    throw LibraryTransferError.recordIdentityMismatch(.meeting)
                }
                meetings.append(record)

            case .note:
                let record: NoteRecord
                do {
                    record = try decoder.decode(NoteRecord.self, from: entry.payload)
                } catch {
                    throw LibraryTransferError.recordDecodeFailed(.note)
                }
                guard record.id == entry.id else {
                    throw LibraryTransferError.recordIdentityMismatch(.note)
                }
                notes.append(record)

            case .fact:
                let record: MemoryFact
                do {
                    record = try decoder.decode(MemoryFact.self, from: entry.payload)
                } catch {
                    throw LibraryTransferError.recordDecodeFailed(.fact)
                }
                guard record.id == entry.id else {
                    throw LibraryTransferError.recordIdentityMismatch(.fact)
                }
                facts.append(record)

            case .chat:
                let record: ChatSession
                do {
                    record = try decoder.decode(ChatSession.self, from: entry.payload)
                } catch {
                    throw LibraryTransferError.recordDecodeFailed(.chat)
                }
                guard record.id == entry.id else {
                    throw LibraryTransferError.recordIdentityMismatch(.chat)
                }
                chatSessions.append(record)

            case .audio, .task:
                throw LibraryTransferError.unsupportedEntryKind(entry.kind)
            }
        }

        let snapshot = LibraryTransferSnapshot(
            meetings: meetings,
            notes: notes,
            facts: facts,
            chatSessions: chatSessions
        )
        try validate(snapshot)
        return snapshot
    }

    /// Structural validation of a snapshot before it is written or handed to
    /// the store bridge.
    ///
    /// Validated:
    /// - every record kind has unique record IDs (and no ID is reused across
    ///   kinds, matching LibraryArchive's archive-wide record identity);
    /// - confirmed meeting-to-meeting links reference a meeting in the snapshot
    ///   (never self, no duplicates);
    /// - note links reference a meeting or note in the snapshot (never self, no
    ///   duplicates);
    /// - a memory fact's provenance record (meeting or note) exists.
    ///
    /// Deliberately NOT treated as corruption:
    /// - fact evidence, segment IDs, titles or quotes whose text changed since
    ///   a confirmation; an existing source with changed text is valid stale
    ///   evidence and the app already flags it;
    /// - chat citations to deleted sources, changed segments or deleted facts,
    ///   manual-fact placeholder citations (kind .note with a factID and no
    ///   matching note), missing meeting-scope targets and persisted stale
    ///   flags. ChatHistory keeps deleted-source turns intentionally and
    ///   decides currentness at read time, so rejecting those would reject valid
    ///   historical chats.
    static func validate(_ snapshot: LibraryTransferSnapshot) throws {
        let meetingIDs = Set(snapshot.meetings.map(\.id))
        let noteIDs = Set(snapshot.notes.map(\.id))

        var seenIDs = Set<UUID>()
        for meeting in snapshot.meetings {
            guard seenIDs.insert(meeting.id).inserted else {
                throw LibraryTransferError.duplicateRecordID(.meeting)
            }
        }
        for note in snapshot.notes {
            guard seenIDs.insert(note.id).inserted else {
                throw LibraryTransferError.duplicateRecordID(.note)
            }
        }
        for fact in snapshot.facts {
            guard seenIDs.insert(fact.id).inserted else {
                throw LibraryTransferError.duplicateRecordID(.fact)
            }
        }
        for session in snapshot.chatSessions {
            guard seenIDs.insert(session.id).inserted else {
                throw LibraryTransferError.duplicateRecordID(.chat)
            }
        }

        for meeting in snapshot.meetings {
            var linked = Set<UUID>()
            for target in meeting.linkedMeetingIDs ?? [] {
                if target == meeting.id {
                    throw LibraryTransferError.meetingLinksToSelf
                }
                guard meetingIDs.contains(target) else {
                    throw LibraryTransferError.linkedMeetingMissing
                }
                guard linked.insert(target).inserted else {
                    throw LibraryTransferError.duplicateMeetingLink
                }
            }
        }

        for note in snapshot.notes {
            var linked = Set<MemoryLink>()
            for link in note.links {
                guard linked.insert(link).inserted else {
                    throw LibraryTransferError.duplicateNoteLink
                }
                switch link.kind {
                case .meeting:
                    guard meetingIDs.contains(link.id) else {
                        throw LibraryTransferError.noteLinkMissing
                    }
                case .note:
                    if link.id == note.id {
                        throw LibraryTransferError.noteLinksToSelf
                    }
                    guard noteIDs.contains(link.id) else {
                        throw LibraryTransferError.noteLinkMissing
                    }
                }
            }
        }

        for fact in snapshot.facts {
            guard let source = fact.source else { continue }
            switch source.kind {
            case .meeting:
                guard meetingIDs.contains(source.recordID) else {
                    throw LibraryTransferError.factSourceMissing
                }
            case .note:
                guard noteIDs.contains(source.recordID) else {
                    throw LibraryTransferError.factSourceMissing
                }
            }
        }

        for session in snapshot.chatSessions {
            var turnIDs = Set<UUID>()
            for turn in session.turns {
                guard turnIDs.insert(turn.id).inserted else {
                    throw LibraryTransferError.duplicateTurnID
                }
                // Citation targets and stale flags are preserved verbatim.
                // They are intentionally allowed to reference deleted or
                // changed sources; see the validation note above.
            }
        }
    }

    // MARK: File encode / decode

    /// Encodes and encrypts with the passphrase slot into a new protected
    /// temporary file. Call off the main actor; removes the file on failure.
    static func encode(snapshot: LibraryTransferSnapshot, passphrase: String, to url: URL) throws {
        let contents = try contents(from: snapshot)
        let fileManager = FileManager.default
        guard fileManager.createFile(
            atPath: url.path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.complete]
        ) else {
            throw LibraryTransferError.unwritableBackup
        }

        do {
            let handle = try FileHandle(forWritingTo: url)
            do {
                var sink = LibraryTransferFileSink(handle: handle)
                try LibraryArchive.encode(
                    contents,
                    passphraseFallback: passphrase,
                    to: &sink,
                    limits: limits
                )
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        } catch let error as LibraryTransferError {
            try? fileManager.removeItem(at: url)
            throw error
        } catch let error as LibraryArchiveError {
            try? fileManager.removeItem(at: url)
            throw LibraryTransferError.archive(error)
        } catch {
            try? fileManager.removeItem(at: url)
            throw LibraryTransferError.unwritableBackup
        }
    }

    /// Streams an archive from disk, authenticates and fully validates it, and
    /// returns only complete snapshot contents. Call off the main actor.
    static func decode(from url: URL, passphrase: String) throws -> LibraryTransferSnapshot {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw LibraryTransferError.unreadableBackup
        }
        defer { try? handle.close() }

        var source = LibraryTransferFileSource(handle: handle)
        let contents: ArchiveContents
        do {
            contents = try LibraryArchive.decode(
                from: &source,
                credential: .passphrase(passphrase),
                limits: limits
            )
        } catch let error as LibraryArchiveError {
            throw LibraryTransferError.archive(error)
        } catch {
            throw LibraryTransferError.unreadableBackup
        }

        let snapshot = try snapshot(from: contents)
        guard snapshot.counts.total > 0 else {
            throw LibraryTransferError.emptyBackup
        }
        return snapshot
    }
}

// MARK: - Bounded file transport and scratch files

private struct LibraryTransferFileSink: ArchiveByteSink {
    let handle: FileHandle

    mutating func write(_ bytes: Data) throws {
        try handle.write(contentsOf: bytes)
    }
}

private struct LibraryTransferFileSource: ArchiveByteSource {
    let handle: FileHandle

    mutating func read(upTo count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        return try handle.read(upToCount: count) ?? Data()
    }
}

private enum LibraryTransferScratch {
    static func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("HootzLibraryTransfer", isDirectory: true)
    }

    static func reset() {
        let fileManager = FileManager.default
        let dir = directory()
        try? fileManager.removeItem(at: dir)
        try? fileManager.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
    }

    static func makeFileURL() -> URL {
        directory().appendingPathComponent(
            "transfer-\(UUID().uuidString.lowercased()).\(LibraryTransferArchive.fileExtension)",
            isDirectory: false
        )
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory())
    }
}

// MARK: - Files exporter payload

/// Transferable wrapper around the finished opaque archive file. The system
/// exporter copies the file to the user's chosen Files / iCloud Drive
/// location; Hootz never loads the ciphertext into the UI and never writes to
/// the destination itself.
struct LibraryTransferExport: Transferable {
    let fileURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: LibraryTransferArchive.contentType) { item in
            SentTransferredFile(item.fileURL)
        }
    }
}

// MARK: - SwiftUI flow

@MainActor
struct LibraryTransferView: View {
    let probe: SpeechProbe
    let privacyGate: PrivacyGate

    @Environment(\.scenePhase) private var scenePhase

    @State private var passphrase = ""
    @State private var confirmation = ""

    @State private var isWorking = false
    @State private var workingLabel = ""
    @State private var notice: String?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?

    @State private var exportItem: LibraryTransferExport?
    @State private var exportFilename = "Hootz Library Backup"
    @State private var isExporting = false

    @State private var isImporting = false
    @State private var restoreCredential: String?
    @State private var restoreGrant: PrivacyGrant?
    @State private var pendingRestore: LibraryTransferSnapshot?
    @State private var pendingRestoreCounts: LibraryTransferCounts?

    init(probe: SpeechProbe, privacyGate: PrivacyGate) {
        self.probe = probe
        self.privacyGate = privacyGate
    }

    private var hasLibraryContent: Bool {
        !probe.meetings.isEmpty
            || !probe.notes.isEmpty
            || !probe.facts.isEmpty
            || !probe.chatSessions.isEmpty
    }

    var body: some View {
        Group {
            if scenePhase == .active {
                content
            } else {
                privacyCover
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            handleScenePhaseChange(newPhase)
        }
        .onDisappear {
            handleDisappear()
        }
        .fileExporter(
            isPresented: $isExporting,
            item: exportItem,
            contentTypes: [LibraryTransferArchive.contentType],
            defaultFilename: exportFilename
        ) { result in
            handleExportResult(result)
        } onCancellation: {
            handleExportCancelled()
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [LibraryTransferArchive.contentType, .data],
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        } onCancellation: {
            handleImportCancelled()
        }
    }

    private var content: some View {
        Form {
            HootzPageHeader(
                kicker: "Data & Privacy",
                title: "Backup & Restore",
                symbol: "lock.doc"
            )
            .listRowBackground(Color.clear)

            Section {
                Text("Backups are encrypted on this iPhone with your passphrase and saved through Files - for example to On My iPhone or iCloud Drive. This is not an Apple ID, passkey or synced-Keychain recovery service: Hootz does not store or sync the passphrase, and a forgotten passphrase cannot be recovered.")
                Text("Included: meetings and transcripts, your edits, confirmed tasks, pins, folders and links, notes, memory facts, and historical Ask chats. Not included: raw audio, unfinished recordings or jobs, model weights, and app or device settings.")
                Text("Restore only merges records that are missing from this library. If any record conflicts with this library, the whole merge is rejected; existing records are never replaced or deleted.")
            } header: {
                Text("Before you start")
            }
            .font(.subheadline)
            .listRowBackground(PopiStyle.surface)

            Section {
                SecureField("Passphrase", text: $passphrase)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                SecureField("Confirm passphrase (new backups)", text: $confirmation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                Text("At least \(LibraryTransferArchive.minimumPassphraseCharacters) characters. Capitalization and spaces matter; nothing is trimmed. The confirmation field is used only when creating a backup.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Passphrase")
            } footer: {
                Text("Text-only backups are capped at \(LibraryTransferArchive.maximumPlaintextMegabytes) MB. Portability comes from the backup file plus this passphrase, not from an account.")
            }
            .listRowBackground(PopiStyle.surface)

            Section {
                Button {
                    beginBackup()
                } label: {
                    Label("Create encrypted backup...", systemImage: "lock.doc")
                }
                .disabled(isWorking || isExporting || isImporting || pendingRestore != nil || !hasLibraryContent || scenePhase != .active)

                Button {
                    beginRestoreImport()
                } label: {
                    Label("Restore from backup file...", systemImage: "square.and.arrow.down")
                }
                .disabled(isWorking || isExporting || isImporting || pendingRestore != nil || scenePhase != .active)
            } header: {
                Text("Backup and restore")
            } footer: {
                Text("Face ID or your device passcode is required before a backup is written or a restore is applied.")
            }
            .listRowBackground(PopiStyle.surface)

            if let counts = pendingRestoreCounts {
                Section {
                    Text("\(counts.meetings) meetings, \(counts.notes) notes, \(counts.facts) memory facts, \(counts.chatSessions) chats")
                        .font(.callout)
                    Button {
                        mergePendingRestore()
                    } label: {
                        Label("Merge into library", systemImage: "arrow.down.doc")
                    }
                    .disabled(isWorking)
                    Button("Cancel", role: .cancel) {
                        cancelPendingRestore()
                    }
                    .disabled(isWorking)
                } header: {
                    Text("Backup checked")
                } footer: {
                    Text("Only records that are not already in this library are added. A conflict rejects the entire merge. Raw audio and unfinished jobs are not restored.")
                }
            }

            if isWorking {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(workingLabel)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let notice {
                Section {
                    Text(notice)
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(PopiStyle.recording)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(PopiStyle.canvas)
        .tint(PopiStyle.accent)
        .navigationTitle("Backup & Restore")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Shown whenever the scene is not active so passphrase fields, status and
    /// the restore preview never appear in the app switcher snapshot.
    private var privacyCover: some View {
        ZStack {
            PopiStyle.canvas.ignoresSafeArea()
            VStack(spacing: 12) {
                Image(systemName: "lock.fill")
                    .font(.largeTitle)
                    .foregroundStyle(PopiStyle.accent)
                Text("Backup & Restore")
                    .font(.headline)
                Text("Hidden while Hootz isn't active.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding()
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Backup flow

    private func beginBackup() {
        guard !isWorking, !isExporting, !isImporting else { return }
        errorMessage = nil
        notice = nil
        do {
            try LibraryTransferArchive.validateNewPassphrase(passphrase, confirmation: confirmation)
        } catch {
            errorMessage = message(for: error)
            return
        }

        let phrase = passphrase
        isWorking = true
        workingLabel = "Authenticating..."
        activeTask?.cancel()
        activeTask = Task { @MainActor in
            let authorization = await self.privacyGate.authorizeSensitiveAction(.backup)
            guard case .granted(let grant) = authorization else {
                self.finishWorking()
                self.errorMessage = self.describeAuthFailure(authorization, operation: "Backup")
                return
            }
            guard !Task.isCancelled, self.scenePhase != .background else {
                self.finishWorking()
                return
            }

            self.workingLabel = "Preparing backup..."
            // The one main-actor read of live library state for this backup.
            let snapshot = LibraryTransferSnapshot(
                meetings: self.probe.meetings,
                notes: self.probe.notes,
                facts: self.probe.facts,
                chatSessions: self.probe.chatSessions
            )
            guard snapshot.counts.total > 0 else {
                self.finishWorking()
                self.errorMessage = LibraryTransferError.nothingToBackUp.errorDescription
                return
            }

            LibraryTransferScratch.reset()
            let fileURL = LibraryTransferScratch.makeFileURL()
            do {
                try await Task.detached(priority: .userInitiated) { () -> Void in
                    try LibraryTransferArchive.encode(snapshot: snapshot, passphrase: phrase, to: fileURL)
                }.value
            } catch {
                try? FileManager.default.removeItem(at: fileURL)
                self.finishWorking()
                self.errorMessage = self.message(for: error)
                return
            }

            // Guard immediately before the external write: the backup grant
            // must still be valid for this generation and the scene active.
            guard !Task.isCancelled, self.scenePhase == .active,
                  self.privacyGate.isAuthorized(grant, for: .backup) else {
                try? FileManager.default.removeItem(at: fileURL)
                self.finishWorking()
                self.errorMessage = LibraryTransferError.authenticationRequired.errorDescription
                return
            }

            self.finishWorking()
            self.errorMessage = nil
            self.notice = nil
            self.exportFilename = "Hootz Library Backup"
            self.exportItem = LibraryTransferExport(fileURL: fileURL)
            self.isExporting = true
        }
    }

    private func handleExportResult(_ result: Result<URL, Error>) {
        isExporting = false
        if let url = exportItem?.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        exportItem = nil
        switch result {
        case .success:
            passphrase = ""
            confirmation = ""
            errorMessage = nil
            notice = "Encrypted backup saved. Keep the passphrase safe - Hootz cannot recover it."
        case .failure(let error):
            if (error as NSError).code == NSUserCancelledError {
                errorMessage = nil
                notice = "Backup not saved."
            } else {
                errorMessage = "The backup could not be saved: \(error.localizedDescription)"
            }
        }
    }

    private func handleExportCancelled() {
        isExporting = false
        if let url = exportItem?.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
        exportItem = nil
        errorMessage = nil
        notice = "Backup not saved."
    }

    // MARK: Restore flow

    private func beginRestoreImport() {
        guard !isWorking, !isExporting, !isImporting else { return }
        errorMessage = nil
        notice = nil
        do {
            try LibraryTransferArchive.validateExistingPassphrase(passphrase)
        } catch {
            errorMessage = message(for: error)
            return
        }

        let phrase = passphrase
        isWorking = true
        workingLabel = "Authenticating..."
        activeTask?.cancel()
        activeTask = Task { @MainActor in
            let authorization = await self.privacyGate.authorizeSensitiveAction(.restore)
            guard case .granted(let grant) = authorization else {
                self.finishWorking()
                self.errorMessage = self.describeAuthFailure(authorization, operation: "Restore")
                return
            }
            guard !Task.isCancelled, self.scenePhase != .background else {
                self.finishWorking()
                return
            }
            self.finishWorking()
            self.restoreCredential = phrase
            self.restoreGrant = grant
            self.isImporting = true
        }
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        isImporting = false
        let phrase = restoreCredential
        let grant = restoreGrant
        restoreCredential = nil

        let selectedURL: URL?
        switch result {
        case .success(let urls):
            selectedURL = urls.first
        case .failure(let error):
            restoreGrant = nil
            if (error as NSError).code == NSUserCancelledError {
                errorMessage = nil
                notice = "Restore cancelled. Nothing was changed."
            } else {
                errorMessage = "The backup file could not be opened: \(error.localizedDescription)"
            }
            return
        }

        guard let url = selectedURL else {
            restoreGrant = nil
            errorMessage = nil
            notice = "Restore cancelled. Nothing was changed."
            return
        }
        guard let phrase, let grant else {
            restoreGrant = nil
            errorMessage = LibraryTransferError.authenticationRequired.errorDescription
            return
        }
        guard scenePhase != .background,
              privacyGate.isAuthorized(grant, for: .restore) else {
            restoreGrant = nil
            pendingRestore = nil
            pendingRestoreCounts = nil
            errorMessage = LibraryTransferError.authenticationRequired.errorDescription
            return
        }

        errorMessage = nil
        notice = nil
        pendingRestore = nil
        pendingRestoreCounts = nil
        isWorking = true
        workingLabel = "Checking backup..."
        activeTask?.cancel()
        activeTask = Task { @MainActor in
            let outcome: Result<LibraryTransferSnapshot, LibraryTransferError> =
                await Task.detached(priority: .userInitiated) { () -> Result<LibraryTransferSnapshot, LibraryTransferError> in
                    let didStart = url.startAccessingSecurityScopedResource()
                    defer {
                        if didStart { _ = url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        return .success(try LibraryTransferArchive.decode(from: url, passphrase: phrase))
                    } catch let error as LibraryTransferError {
                        return .failure(error)
                    } catch {
                        return .failure(.unreadableBackup)
                    }
                }.value

            // Guard before showing decoded state: re-check the restore grant
            // and require an active scene. On any failure the decoded snapshot
            // is discarded and nothing reaches the store.
            guard !Task.isCancelled, self.scenePhase == .active,
                  self.privacyGate.isAuthorized(grant, for: .restore) else {
                self.finishWorking()
                self.restoreGrant = nil
                self.pendingRestore = nil
                self.pendingRestoreCounts = nil
                self.errorMessage = LibraryTransferError.authenticationRequired.errorDescription
                return
            }

            self.finishWorking()
            switch outcome {
            case .success(let snapshot):
                self.restoreGrant = grant
                self.pendingRestore = snapshot
                self.pendingRestoreCounts = snapshot.counts
            case .failure(let error):
                self.restoreGrant = nil
                self.errorMessage = self.message(for: error)
            }
        }
    }

    private func handleImportCancelled() {
        isImporting = false
        restoreCredential = nil
        restoreGrant = nil
        errorMessage = nil
        notice = "Restore cancelled. Nothing was changed."
    }

    private func cancelPendingRestore() {
        pendingRestore = nil
        pendingRestoreCounts = nil
        restoreGrant = nil
        restoreCredential = nil
        errorMessage = nil
        notice = "Restore cancelled. Nothing was changed."
    }

    /// Hands the validated snapshot to the store's atomic, conservative merge
    /// bridge. The only mutation this flow can request; it never replaces or
    /// deletes existing records or touches raw audio/jobs.
    private func mergePendingRestore() {
        guard !isWorking, let snapshot = pendingRestore, let grant = restoreGrant else { return }
        errorMessage = nil
        notice = nil
        // Guard immediately before atomic adoption: a valid restore grant for
        // this generation and an active scene are required.
        guard scenePhase == .active, privacyGate.isAuthorized(grant, for: .restore) else {
            pendingRestore = nil
            pendingRestoreCounts = nil
            restoreGrant = nil
            errorMessage = LibraryTransferError.authenticationRequired.errorDescription
            return
        }

        do {
            try probe.mergeRestoredLibrary(snapshot)
        } catch {
            errorMessage = "Nothing was changed: \(error.localizedDescription)"
            return
        }

        pendingRestore = nil
        pendingRestoreCounts = nil
        restoreGrant = nil
        restoreCredential = nil
        passphrase = ""
        confirmation = ""
        // Grants are generation-bound: relock after a library-changing merge so
        // any later sensitive action re-authorizes against the new library.
        privacyGate.lock()
        notice = "Backup merged. Your existing records were kept."
    }

    // MARK: Scene redaction and cleanup

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        guard newPhase != .active else { return }
        // Never keep a decoded snapshot preview across scene transitions.
        pendingRestore = nil
        pendingRestoreCounts = nil
        notice = nil

        if newPhase == .background {
            activeTask?.cancel()
            activeTask = nil
            isWorking = false
            workingLabel = ""
            passphrase = ""
            confirmation = ""
            restoreCredential = nil
            restoreGrant = nil
            errorMessage = nil
        } else if activeTask == nil && !isImporting && !isExporting {
            // Inactive with no authentication, picker or exporter in flight:
            // clear the passphrase fields and pending preview grant. While a
            // Face ID prompt or Files picker is up, its in-flight state keeps
            // the grant/credential until it returns or the app backgrounds.
            passphrase = ""
            confirmation = ""
            restoreCredential = nil
            restoreGrant = nil
            errorMessage = nil
        }
    }

    private func handleDisappear() {
        activeTask?.cancel()
        activeTask = nil
        isWorking = false
        workingLabel = ""
        passphrase = ""
        confirmation = ""
        restoreCredential = nil
        restoreGrant = nil
        pendingRestore = nil
        pendingRestoreCounts = nil
        notice = nil
        errorMessage = nil
        if !isExporting {
            exportItem = nil
            LibraryTransferScratch.removeAll()
        }
    }

    // MARK: Small helpers

    private func finishWorking() {
        activeTask = nil
        isWorking = false
        workingLabel = ""
    }

    private func message(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    private func describeAuthFailure(_ result: PrivacyAuthorizationResult, operation: String) -> String {
        switch result {
        case .granted:
            return ""
        case .cancelled:
            return "Authentication was cancelled. \(operation) did not continue."
        case .unavailable:
            return "Device authentication isn't available on this iPhone. Set a device passcode and try again."
        case .locked:
            return "Hootz is locked. Unlock Hootz and try again."
        case .failed:
            return "Authentication failed. \(operation) did not continue."
        }
    }
}

#endif
