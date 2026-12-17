import CommonCrypto
import CryptoKit
import Foundation

// Protected, iCloud-portable library backup container (Gate 5, S2; Wave D2,
// revised for the founder's iCloud recovery / passkey direction).
//
// This file is a pure, Foundation/CryptoKit service. It owns no app paths, no
// sandbox locations, no SQLite handle, no UI and no passphrase storage. The
// coordinator supplies archive bytes through `ArchiveByteSource` /
// `ArchiveByteSink` and can therefore place the same opaque archive bytes in
// iCloud Drive, a CloudKit record asset, or another user-selected destination,
// then restore them on a second device signed into the same Apple ID. Nothing
// here touches the active library, so a failed decode cannot partially
// activate a restore.
//
// KEY / RECOVERY POLICY (format v2)
// --------------------------------
// The archive content is encrypted with a random 32-byte data key (DEK). The
// DEK is wrapped (AES-256-GCM key wrap) independently for up to three optional
// recipients; at least one recipient is required at encode time:
//
//   1. Passkey PRF (preferred when available): the coordinator registers or
//      asserts a synced passkey with AuthenticationServices using the WebAuthn
//      PRF extension (iOS 18+; this project targets iOS 27) and passes the
//      resulting 32-byte PRF SymmetricKey plus credential ID in
//      `ArchivePasskeyPRFKey`. This service derives a key-wrapping key from
//      that PRF output. A passkey in iCloud Keychain is available on a second
//      device signed into the same Apple ID.
//   2. Synced iCloud Keychain recovery key (reliable fallback): a random
//      32-byte secret (`ArchiveSyncedRecoveryKey.secret`) that the coordinator
//      stores as a synchronizable Keychain item (`kSecAttrSynchronizable`,
//      accessible when unlocked, not ThisDeviceOnly) under a content-free
//      reference. Access to backup/restore is gated by device-owner
//      authentication through `PrivacyGate` (LocalAuthentication,
//      `.deviceOwnerAuthentication`). This path does not depend on passkey PRF
//      output consistency across devices.
//   3. Optional passphrase fallback: only when the user explicitly chooses it.
//      PBKDF2-HMAC-SHA256 + HKDF derive a separate wrapping key. Adding this
//      slot makes the archive independently recoverable from the passphrase,
//      but also makes offline passphrase guessing possible; omit it for
//      iCloud-only protection.
//
// Passkey feasibility note: AuthenticationServices exposes the WebAuthn PRF
// extension (registration/assertion input and `SymmetricKey` output) on
// iOS 18+, so wrapping a local DEK with a passkey is technically feasible
// without a custom cipher. It is not yet clean enough to be the *only*
// recovery factor: PRF output depends on the passkey credential, provider and
// PRF salt, requires a configured relying-party/associated-domain setup, and
// has reported cross-device inconsistencies for synced passkeys and different
// authenticator attachments. The archive therefore supports a passkey PRF
// slot but recommends the synced iCloud Keychain + device-owner recovery slot
// (or the user's passphrase fallback) as an independent recovery path. This
// file never invokes AuthenticationServices; the coordinator supplies the PRF
// key. The tradeoff: passkeys provide a smooth, synced unlock factor, while
// the synced recovery key provides deterministic second-phone recovery once
// the same Apple ID can read the synchronizable Keychain item.
//
// ICloud restore requirements (coordinator, not this file):
// - Same Apple ID on both devices, iCloud Keychain enabled (and, for synced
//   passkeys, passkey sync enabled), with the passkey/recovery item synced.
// - CloudKit private database container + iCloud container entitlement, or
//   iCloud Drive document/ubiquity container entitlement, plus the app's
//   associated-domains/webcredentials setup if using native passkeys.
// - CloudKit/iCloud Drive conflict handling: treat every backup as an
//   immutable versioned object identified by archiveID/record name; never
//   overwrite the only copy or the live library. Compare revisions/hashes,
//   keep both conflicting backups if the cloud reports a conflict, let the
//   user pick, and only adopt a decoded archive through a staged generation.
// - Keychain item sync is asynchronous: if the synced recovery key or passkey
//   has not arrived on the second device yet, prompt retry; do not fall back
//   to an unencrypted copy or silently create a new key that cannot open the
//   existing archive.
//
// FORMAT v2 ("HZARCHIV", big-endian fields)
// -----------------------------------------
//   prefix (36 bytes)
//     magic             8   ASCII "HZARCHIV"
//     formatVersion     2   UInt16 = 2
//     wrapAlgorithm     1   UInt8 = 1  (AES-256-GCM key wrap of the data key)
//     contentAlgorithm  1   UInt8 = 1  (AES-256-GCM content frames)
//     flags             2   UInt16 = 0 (reserved; nonzero rejected)
//     chunkSize         4   UInt32 (plaintext bytes per entry frame)
//     archiveID        16   random per archive
//     slotCount         2   UInt16 = 1...3, unique kinds in ascending order
//   key slots, slotCount records, kinds ascending (1 passkey, 2 iCloud key,
//   3 passphrase); each record is:
//     kind              1   UInt8
//     flags             1   UInt8 = 0
//     credentialLength  2   UInt16
//     credential        N   kind 1: passkey credential ID (1...256 bytes)
//                            kind 2: synced key reference (16 bytes)
//                            kind 3: kdfIterations UInt32 + salt (32 bytes) = 36
//     wrapNonce        12   random per slot (AES-GCM nonce for key wrap)
//     wrappedKey       48   32-byte ciphertext + 16-byte tag of the DEK
//   nonceBase          12   random per archive (frame nonce prefix)
//
//   frames, in order (manifest frame, then entry frames in manifest order):
//     plaintextLength   4   UInt32, <= chunkSize (manifest <= manifest limit)
//     ciphertext        N   AES-256-GCM ciphertext
//     tag              16   AES-256-GCM tag
//
// Protection:
// - AES-256-GCM from CryptoKit only. No custom cipher. Key derivation uses
//   CryptoKit HKDF-SHA256 and, for the optional passphrase slot,
//   CommonCrypto PBKDF2-HMAC-SHA256 (600,000 iterations by default).
// - Passkey KEK = HKDF-SHA256(ikm: PRF output, salt: archiveID,
//   info: "hootz.library.archive.v2/keywrap/passkey").
// - iCloud recovery KEK = HKDF-SHA256(ikm: synced secret, salt: archiveID,
//   info: "hootz.library.archive.v2/keywrap/icloud").
// - Passphrase KEK = HKDF-SHA256(ikm: PBKDF2-HMAC-SHA256(passphrase UTF-8,
//   salt: slot salt, iterations), salt: archiveID,
//   info: "hootz.library.archive.v2/keywrap/passphrase").
// - Key-wrap AAD = "hootz.library.archive.v2/keywrap" || prefix || kind ||
//   slotFlags || credentialLength || credential || wrapNonce. Every slot is
//   bound to the header prefix and its credential metadata.
// - Content key = HKDF-SHA256(ikm: DEK, salt: archiveID,
//   info: "hootz.library.archive.v2/content").
// - Frame nonce = nonceBase with its last four bytes XORed with the big-endian
//   UInt32 frame index (0 = manifest, then entries in order). A 32-bit frame
//   index overflow is rejected.
// - Frame AAD = "hootz.library.archive.v2/content" || full header bytes ||
//   frameKind (0 manifest, 1 entry) || entryIndex (4) || chunkIndex (4) ||
//   plaintextLength (4). The complete header, frame position and length are
//   authenticated. Reordering frames, swapping manifest/entry frames, editing
//   the wrapped key, archiveID, nonceBase or chunkSize fails authentication
//   (or is rejected earlier for unsupported versions/algorithms/flags).
// - The manifest is encrypted and authenticated like any other frame. It lists
//   every entry once in canonical ascending name order with plaintext byte
//   count, lowercase SHA-256 and chunk count. Decode validates the manifest,
//   authenticates every chunk, re-hashes every assembled entry and rejects
//   size/digest mismatches, duplicate IDs, noncanonical/path-like names,
//   trailing bytes and declared/actual oversize before returning anything.
//
// Entry names are canonical and ID-based: `<directory>/<lowercase-uuid>`,
// where directory is one of meetings, notes, tasks, facts, chats, audio. No
// title, filename or user-controlled path ever becomes an archive entry name,
// so there is no path traversal surface. Payload bytes are opaque to this
// container.
//
// Secrets handling: the data key, passkey PRF output, synced recovery secret
// and optional passphrase are used only in memory for key derivation/wrapping
// and are never stored in the archive, in errors or on disk by this service.
// Callers must not log them. Passphrases are not Unicode- or whitespace-
// normalized: exact UTF-8 bytes are used.
//
// Integration seams for SpeechProbe / library adoption:
// - Backup: serialize with capture/queue/deletion and build one consistent
//   snapshot. Include meetings, notes, tasks (including confirmed action
//   items), facts, chats and only explicitly selected retained audio; exclude
//   scratch audio, legacy safety copies, model weights, auth state and
//   device-local settings. Encode directly into a protected staging sink, then
//   copy the finished opaque archive to the user's iCloud destination.
// - Restore: obtain a `.restore` PrivacyGate grant, fetch the archive bytes
//   through an `ArchiveByteSource`, and decode with the current device's
//   passkey PRF output or synced recovery key (or the optional passphrase).
//   Decode returns only after the entire archive verifies. The coordinator
//   then stages entries into a new generation directory, verifies references
//   and atomically switches the current-generation pointer. Never apply
//   entries one by one to the live library, and keep the prior generation
//   until reopen succeeds.
// - `decode` materializes validated plaintext entries in memory before
//   returning them, bounded by `ArchiveLimits`; the coordinator should choose
//   limits appropriate for the device and use the archive-byte streaming
//   seams for I/O.

enum LibraryArchiveError: Error, Equatable, Sendable, LocalizedError {
    case emptyPassphrase
    case passphraseTooLong
    case missingKeyPolicy
    case invalidPasskeyKey
    case invalidRecoveryKey
    case invalidKeySlot
    case noMatchingKeySlot
    case invalidLimits
    case invalidSealingMaterial
    case invalidMagic
    case unsupportedFormatVersion(Int)
    case unsupportedKeyWrap
    case unsupportedCipher
    case unsupportedHeaderFlags
    case unsupportedChunkSize
    case unsupportedKDFParameters
    case oversizedArchive
    case oversizedEntry
    case tooManyEntries
    case truncatedArchive
    case malformedArchive
    case authenticationFailed
    case invalidManifest
    case invalidEntryName
    case duplicateEntryName
    case duplicateEntryID
    case sizeMismatch
    case digestMismatch
    case trailingData
    case keyDerivationFailed
    case encryptionFailed

    var errorDescription: String? {
        switch self {
        case .emptyPassphrase:
            return "A backup passphrase is required."
        case .passphraseTooLong:
            return "The backup passphrase is too long."
        case .missingKeyPolicy:
            return "A passkey, iCloud recovery key or passphrase is required."
        case .invalidPasskeyKey:
            return "The passkey credential or PRF key is invalid."
        case .invalidRecoveryKey:
            return "The iCloud recovery key is invalid."
        case .invalidKeySlot:
            return "The backup key-wrapping slot is invalid."
        case .noMatchingKeySlot:
            return "No backup key slot matches this device's recovery credential."
        case .invalidLimits:
            return "The archive limits are invalid."
        case .invalidSealingMaterial:
            return "The archive nonce, salt or data-key material is invalid."
        case .invalidMagic:
            return "This is not a Hootz library backup."
        case .unsupportedFormatVersion(let version):
            return "Unsupported backup format version \(version)."
        case .unsupportedKeyWrap:
            return "Unsupported backup key-wrapping method."
        case .unsupportedCipher:
            return "Unsupported backup encryption method."
        case .unsupportedHeaderFlags:
            return "Unsupported backup header flags."
        case .unsupportedChunkSize:
            return "Unsupported backup chunk size."
        case .unsupportedKDFParameters:
            return "Unsupported backup key-derivation parameters."
        case .oversizedArchive:
            return "The backup exceeds the allowed archive or manifest size."
        case .oversizedEntry:
            return "A backup entry exceeds the allowed size."
        case .tooManyEntries:
            return "The backup contains too many entries."
        case .truncatedArchive:
            return "The backup is incomplete."
        case .malformedArchive:
            return "The backup container is malformed."
        case .authenticationFailed:
            return "The recovery credential is wrong or the backup has been altered."
        case .invalidManifest:
            return "The backup manifest is invalid."
        case .invalidEntryName:
            return "The backup contains a noncanonical entry name."
        case .duplicateEntryName:
            return "The backup contains a duplicate entry."
        case .duplicateEntryID:
            return "The backup contains a duplicate record identifier."
        case .sizeMismatch:
            return "A backup entry does not match its declared size."
        case .digestMismatch:
            return "A backup entry failed its integrity check."
        case .trailingData:
            return "The backup contains unexpected trailing data."
        case .keyDerivationFailed:
            return "The backup key could not be derived."
        case .encryptionFailed:
            return "The backup could not be encrypted."
        }
    }
}

// MARK: - Entry identity and contents

/// Record families that may appear in a protected library backup. Directory
/// names are fixed and never derive from user content.
enum ArchiveEntryKind: String, Codable, CaseIterable, Hashable, Sendable {
    case meeting
    case note
    case task
    case fact
    case chat
    case audio

    var directory: String {
        switch self {
        case .meeting: return "meetings"
        case .note: return "notes"
        case .task: return "tasks"
        case .fact: return "facts"
        case .chat: return "chats"
        case .audio: return "audio"
        }
    }

    init?(directory: String) {
        switch directory {
        case "meetings": self = .meeting
        case "notes": self = .note
        case "tasks": self = .task
        case "facts": self = .fact
        case "chats": self = .chat
        case "audio": self = .audio
        default: return nil
        }
    }
}

/// Canonical, ID-based entry identity. The canonical name is exactly
/// `<kind.directory>/<uuid.uuidString.lowercased()>`.
struct ArchiveEntryID: Hashable, Sendable, Comparable {
    let kind: ArchiveEntryKind
    let recordID: UUID

    var canonicalName: String {
        "\(kind.directory)/\(recordID.uuidString.lowercased())"
    }

    static func < (lhs: ArchiveEntryID, rhs: ArchiveEntryID) -> Bool {
        lhs.canonicalName < rhs.canonicalName
    }

    /// Strict parser for canonical entry names. Rejects wrong directory,
    /// uppercase or malformed UUIDs, extra path components, traversal tokens,
    /// backslashes, percent-encoding, NUL and any other path-like value.
    static func parse(_ name: String) -> ArchiveEntryID? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        guard let kind = ArchiveEntryKind(directory: String(parts[0])) else { return nil }
        let rawID = String(parts[1])
        guard rawID.utf8.count == 36 else { return nil }
        guard let uuid = UUID(uuidString: rawID) else { return nil }
        guard uuid.uuidString.lowercased() == rawID else { return nil }
        return ArchiveEntryID(kind: kind, recordID: uuid)
    }
}

/// One archive payload. Payload bytes are opaque to the container; the
/// coordinator owns their schema (for example canonical JSON per record).
struct ArchiveEntry: Equatable, Sendable {
    let kind: ArchiveEntryKind
    let id: UUID
    let payload: Data

    init(kind: ArchiveEntryKind, id: UUID, payload: Data) {
        self.kind = kind
        self.id = id
        self.payload = payload
    }

    var entryID: ArchiveEntryID {
        ArchiveEntryID(kind: kind, recordID: id)
    }

    var canonicalName: String {
        entryID.canonicalName
    }
}

/// A complete validated library snapshot. Encoding sorts entries by canonical
/// name; decoding returns them in that same canonical order. Equality is
/// value-based, so a failed decode can never replace an active value.
struct ArchiveContents: Equatable, Sendable {
    var entries: [ArchiveEntry]

    init(entries: [ArchiveEntry] = []) {
        self.entries = entries
    }
}

// MARK: - Limits

/// Hard ceilings enforced before allocation/decryption and while parsing.
/// `chunkSize` is the maximum chunk size accepted on decode; encoding writes
/// `limits.chunkSize` into the archive header so a portable archive carries
/// its own chunk layout. A caller may lower ceilings for a device or test;
/// the service fails closed if a limit is invalid or exceeded.
struct ArchiveLimits: Equatable, Sendable {
    var maximumArchiveBytes: Int
    var maximumManifestBytes: Int
    var maximumEntryBytes: Int
    var maximumTotalPlaintextBytes: Int
    var maximumEntryCount: Int
    var chunkSize: Int
    var minimumKDFIterations: UInt32
    var maximumKDFIterations: UInt32

    static let `default` = ArchiveLimits()

    init(
        maximumArchiveBytes: Int = 2 * 1024 * 1024 * 1024,
        maximumManifestBytes: Int = 8 * 1024 * 1024,
        maximumEntryBytes: Int = 1 * 1024 * 1024 * 1024,
        maximumTotalPlaintextBytes: Int = 2 * 1024 * 1024 * 1024,
        maximumEntryCount: Int = 100_000,
        chunkSize: Int = 1 * 1024 * 1024,
        minimumKDFIterations: UInt32 = 100_000,
        maximumKDFIterations: UInt32 = 2_000_000
    ) {
        self.maximumArchiveBytes = maximumArchiveBytes
        self.maximumManifestBytes = maximumManifestBytes
        self.maximumEntryBytes = maximumEntryBytes
        self.maximumTotalPlaintextBytes = maximumTotalPlaintextBytes
        self.maximumEntryCount = maximumEntryCount
        self.chunkSize = chunkSize
        self.minimumKDFIterations = minimumKDFIterations
        self.maximumKDFIterations = maximumKDFIterations
    }
}

// MARK: - Injected byte transport

/// Caller-supplied archive byte source. `read(upTo:)` returns at most `count`
/// bytes and returns empty data only at EOF; short reads are allowed. No file
/// paths are known to `LibraryArchive`.
protocol ArchiveByteSource {
    mutating func read(upTo count: Int) throws -> Data
}

/// Caller-supplied archive byte sink. Bytes are written in order and no
/// external storage layout is known to `LibraryArchive`.
protocol ArchiveByteSink {
    mutating func write(_ bytes: Data) throws
}

/// In-memory source useful for tests and small adapters.
struct DataArchiveByteSource: ArchiveByteSource {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = 0
    }

    mutating func read(upTo count: Int) throws -> Data {
        guard count > 0, offset < data.count else { return Data() }
        let available = data.count - offset
        let take = min(count, available)
        let start = data.index(data.startIndex, offsetBy: offset)
        let end = data.index(start, offsetBy: take)
        offset += take
        return Data(data[start..<end])
    }
}

/// In-memory sink useful for tests and small adapters.
struct DataArchiveByteSink: ArchiveByteSink {
    private(set) var data = Data()

    init() {}

    mutating func write(_ bytes: Data) throws {
        data.append(bytes)
    }
}

// MARK: - Recovery credentials and sealing material

/// Passkey PRF material for one backup. `credentialID` identifies the synced
/// passkey (not secret); `prfOutput` is the 32-byte `SymmetricKey` produced by
/// an AuthenticationServices PRF assertion using the app's fixed PRF salt.
/// The coordinator obtains this from AuthenticationServices; this service
/// never calls AuthenticationServices and never stores `prfOutput`.
struct ArchivePasskeyPRFKey: Sendable {
    static let maximumCredentialIDLength = 256
    static let prfOutputLength = 32

    let credentialID: Data
    let prfOutput: Data

    init(credentialID: Data, prfOutput: Data) {
        self.credentialID = credentialID
        self.prfOutput = prfOutput
    }
}

/// Random recovery secret that the coordinator stores in a synchronizable
/// iCloud Keychain item for second-phone recovery. `reference` is a random,
/// content-free 16-byte key handle; `secret` is the 32-byte key material and
/// must never be written into the archive, logs or errors. Access to backup
/// and restore is gated by `PrivacyGate` device-owner authentication.
struct ArchiveSyncedRecoveryKey: Equatable, Sendable {
    static let referenceLength = 16
    static let secretLength = 32

    let reference: Data
    let secret: Data

    init(reference: Data, secret: Data) {
        self.reference = reference
        self.secret = secret
    }

    static func random() -> ArchiveSyncedRecoveryKey {
        ArchiveSyncedRecoveryKey(
            reference: randomBytes(referenceLength),
            secret: randomBytes(secretLength)
        )
    }

    private static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        for _ in 0..<count {
            bytes.append(UInt8.random(in: 0...255, using: &generator))
        }
        return Data(bytes)
    }
}

/// Credential used to unwrap the random data key on restore.
enum ArchiveUnlockCredential: Sendable {
    /// Output of an AuthenticationServices passkey PRF assertion.
    case passkeyPRF(ArchivePasskeyPRFKey)
    /// Synced iCloud Keychain recovery secret fetched by the coordinator.
    case syncedRecoveryKey(ArchiveSyncedRecoveryKey)
    /// Optional user-chosen fallback passphrase.
    case passphrase(String)
}

/// Per-archive random material. Production encoding passes nil to
/// `LibraryArchive.encode`, which generates fresh random material for every
/// archive. Fixed material exists only for deterministic golden vectors and
/// must never be reused with real backups. `dataKey` is the random DEK wrapped
/// by each key slot; it is never stored unwrapped.
struct ArchiveSealingMaterial: Equatable, Sendable {
    static let archiveIDLength = 16
    static let dataKeyLength = 32
    static let nonceBaseLength = 12
    static let passphraseSaltLength = 32
    static let wrapNonceLength = 12

    let archiveID: Data
    let dataKey: Data
    let nonceBase: Data
    let passphraseSalt: Data
    let passkeyWrapNonce: Data
    let iCloudWrapNonce: Data
    let passphraseWrapNonce: Data

    init(
        archiveID: Data,
        dataKey: Data,
        nonceBase: Data,
        passphraseSalt: Data,
        passkeyWrapNonce: Data,
        iCloudWrapNonce: Data,
        passphraseWrapNonce: Data
    ) {
        self.archiveID = archiveID
        self.dataKey = dataKey
        self.nonceBase = nonceBase
        self.passphraseSalt = passphraseSalt
        self.passkeyWrapNonce = passkeyWrapNonce
        self.iCloudWrapNonce = iCloudWrapNonce
        self.passphraseWrapNonce = passphraseWrapNonce
    }

    static func random() -> ArchiveSealingMaterial {
        ArchiveSealingMaterial(
            archiveID: randomBytes(archiveIDLength),
            dataKey: randomBytes(dataKeyLength),
            nonceBase: randomBytes(nonceBaseLength),
            passphraseSalt: randomBytes(passphraseSaltLength),
            passkeyWrapNonce: randomBytes(wrapNonceLength),
            iCloudWrapNonce: randomBytes(wrapNonceLength),
            passphraseWrapNonce: randomBytes(wrapNonceLength)
        )
    }

    private static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        for _ in 0..<count {
            bytes.append(UInt8.random(in: 0...255, using: &generator))
        }
        return Data(bytes)
    }
}

// MARK: - Wire manifest and private header types

private struct ArchiveManifest: Codable, Equatable {
    var entries: [ArchiveManifestEntry]
}

private struct ArchiveManifestEntry: Codable, Equatable {
    var name: String
    var byteCount: Int
    var sha256: String
    var chunkCount: Int
}

private struct ArchiveKeySlot {
    let kind: UInt8
    let credential: Data
    let wrapNonce: Data
    let wrappedKey: Data
}

private struct ArchiveHeader {
    let chunkSize: Int
    let archiveID: Data
    let slots: [ArchiveKeySlot]
    let nonceBase: Data
    let prefix: Data
    let encoded: Data
}

private struct ValidatedManifestEntry {
    let entryID: ArchiveEntryID
    let byteCount: Int
    let sha256: String
    let chunkCount: Int
}

// MARK: - Archive service

enum LibraryArchive {
    static let formatVersion: UInt16 = 2
    static let defaultKDFIterations: UInt32 = 600_000
    static let headerPrefixLength = 36
    static let maximumPasskeyCredentialLength = ArchivePasskeyPRFKey.maximumCredentialIDLength
    static let maximumSlotCount = 3
    static let maximumPassphraseBytes = 1024

    static let magic = Data("HZARCHIV".utf8)

    private static let keyWrapAlgorithm: UInt8 = 1
    private static let contentAlgorithm: UInt8 = 1
    private static let slotKindPasskey: UInt8 = 1
    private static let slotKindICloud: UInt8 = 2
    private static let slotKindPassphrase: UInt8 = 3
    private static let frameKindManifest: UInt8 = 0
    private static let frameKindEntry: UInt8 = 1
    private static let wrapNonceLength = 12
    private static let wrappedKeyLength = 48
    private static let wrappedCiphertextLength = 32
    private static let wrappedTagLength = 16
    private static let passphraseCredentialLength = 4 + ArchiveSealingMaterial.passphraseSaltLength

    private static let keyWrapAADDomain = Data("hootz.library.archive.v2/keywrap".utf8)
    private static let contentAADDomain = Data("hootz.library.archive.v2/content".utf8)
    private static let passkeyKeyWrapInfo = Data("hootz.library.archive.v2/keywrap/passkey".utf8)
    private static let iCloudKeyWrapInfo = Data("hootz.library.archive.v2/keywrap/icloud".utf8)
    private static let passphraseKeyWrapInfo = Data("hootz.library.archive.v2/keywrap/passphrase".utf8)
    private static let contentKeyInfo = Data("hootz.library.archive.v2/content".utf8)
    private static let derivedKeyLength = 32

    // MARK: Encoding

    /// Encodes a complete snapshot to `sink` as one authenticated encrypted
    /// archive. At least one recovery factor is required:
    /// - `passkeyKey`: passkey PRF output + credential ID (preferred when set up)
    /// - `recoveryKey`: synced iCloud Keychain recovery secret (reliable fallback)
    /// - `passphraseFallback`: optional user passphrase fallback
    ///
    /// Entries are sorted by canonical entry name before framing; duplicate
    /// names/IDs, oversize values and invalid limits throw before the first
    /// byte is written. The sink should be a private staging destination; the
    /// caller copies the finished opaque bytes to iCloud or another destination.
    static func encode<S: ArchiveByteSink>(
        _ contents: ArchiveContents,
        passkeyKey: ArchivePasskeyPRFKey? = nil,
        recoveryKey: ArchiveSyncedRecoveryKey? = nil,
        passphraseFallback: String? = nil,
        to sink: inout S,
        limits: ArchiveLimits = .default,
        sealingMaterial: ArchiveSealingMaterial? = nil
    ) throws {
        try validateLimits(limits)
        _ = try validateKeyInputs(
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphraseFallback
        )
        let material = sealingMaterial ?? ArchiveSealingMaterial.random()
        try validateSealingMaterial(material)

        let sorted = contents.entries.sorted { $0.canonicalName < $1.canonicalName }
        guard sorted.count <= limits.maximumEntryCount else {
            throw LibraryArchiveError.tooManyEntries
        }

        var seenNames = Set<String>()
        var seenIDs = Set<UUID>()
        var totalPlaintext = 0
        var manifestEntries: [ArchiveManifestEntry] = []
        var payloads: [Data] = []
        manifestEntries.reserveCapacity(sorted.count)
        payloads.reserveCapacity(sorted.count)

        for entry in sorted {
            let name = entry.canonicalName
            guard seenNames.insert(name).inserted else {
                throw LibraryArchiveError.duplicateEntryName
            }
            guard seenIDs.insert(entry.id).inserted else {
                throw LibraryArchiveError.duplicateEntryID
            }
            let byteCount = entry.payload.count
            guard byteCount <= limits.maximumEntryBytes else {
                throw LibraryArchiveError.oversizedEntry
            }
            guard byteCount <= limits.maximumTotalPlaintextBytes - totalPlaintext else {
                throw LibraryArchiveError.oversizedArchive
            }
            let chunks = chunkCount(for: byteCount, chunkSize: limits.chunkSize)
            guard chunks <= Int(UInt32.max) else {
                throw LibraryArchiveError.oversizedEntry
            }
            totalPlaintext += byteCount
            manifestEntries.append(ArchiveManifestEntry(
                name: name,
                byteCount: byteCount,
                sha256: sha256Hex(entry.payload),
                chunkCount: chunks
            ))
            payloads.append(entry.payload)
        }

        try writeArchive(
            manifest: ArchiveManifest(entries: manifestEntries),
            payloads: payloads,
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphraseFallback,
            to: &sink,
            limits: limits,
            material: material
        )
    }

#if DEBUG
    /// Test-only writer that skips canonical-name/duplicate/order validation so
    /// `check-archive.swift` can produce validly authenticated archives whose
    /// manifests contain path-like names, duplicate IDs or unsorted entries.
    /// Key wrapping and framing are the production implementations, and the
    /// decoder must still reject those manifests. Never compiled into a
    /// release build.
    static func encodeUncheckedForTesting<S: ArchiveByteSink>(
        rawEntries: [(name: String, payload: Data)],
        passkeyKey: ArchivePasskeyPRFKey? = nil,
        recoveryKey: ArchiveSyncedRecoveryKey? = nil,
        passphraseFallback: String? = nil,
        to sink: inout S,
        limits: ArchiveLimits = .default,
        sealingMaterial: ArchiveSealingMaterial
    ) throws {
        try validateLimits(limits)
        var manifestEntries: [ArchiveManifestEntry] = []
        var payloads: [Data] = []
        manifestEntries.reserveCapacity(rawEntries.count)
        payloads.reserveCapacity(rawEntries.count)

        for raw in rawEntries {
            let byteCount = raw.payload.count
            guard byteCount <= limits.maximumEntryBytes else {
                throw LibraryArchiveError.oversizedEntry
            }
            let chunks = chunkCount(for: byteCount, chunkSize: limits.chunkSize)
            guard chunks <= Int(UInt32.max) else {
                throw LibraryArchiveError.oversizedEntry
            }
            manifestEntries.append(ArchiveManifestEntry(
                name: raw.name,
                byteCount: byteCount,
                sha256: sha256Hex(raw.payload),
                chunkCount: chunks
            ))
            payloads.append(raw.payload)
        }

        try writeArchive(
            manifest: ArchiveManifest(entries: manifestEntries),
            payloads: payloads,
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphraseFallback,
            to: &sink,
            limits: limits,
            material: sealingMaterial
        )
    }
#endif

    // MARK: Decoding

    /// Decodes and fully validates an archive from `source` using one recovery
    /// credential. Returns only after the header, key-slot unwrap, authenticated
    /// manifest, every frame, every entry size and every SHA-256 digest have
    /// been verified and EOF is confirmed. Any error throws instead of
    /// returning partial contents, so the active library is never partially
    /// replaced.
    static func decode<S: ArchiveByteSource>(
        from source: inout S,
        credential: ArchiveUnlockCredential,
        limits: ArchiveLimits = .default
    ) throws -> ArchiveContents {
        try validateLimits(limits)

        // Validate credential shape and passphrase before reading bytes, so an
        // invalid credential fails closed with a precise error.
        let passphraseBytes = try validateCredentialShape(credential)

        var reader = ArchiveReader(source: source, limit: limits.maximumArchiveBytes)
        let header = try readHeader(reader: &reader, limits: limits)
        let dataKey = try unlockDataKey(
            header: header,
            credential: credential,
            passphraseBytes: passphraseBytes
        )
        let contentKey = deriveContentKey(dataKey: dataKey, archiveID: header.archiveID)

        let manifestData = try readFrame(
            reader: &reader,
            contentKey: contentKey,
            header: header.encoded,
            nonceBase: header.nonceBase,
            frameIndex: 0,
            frameKind: frameKindManifest,
            entryIndex: 0,
            chunkIndex: 0,
            maximumPlaintextLength: limits.maximumManifestBytes,
            oversizeError: .oversizedArchive
        )

        let manifest: ArchiveManifest
        do {
            manifest = try JSONDecoder().decode(ArchiveManifest.self, from: manifestData)
        } catch {
            throw LibraryArchiveError.invalidManifest
        }
        guard manifest.entries.count <= limits.maximumEntryCount else {
            throw LibraryArchiveError.tooManyEntries
        }

        let validated = try validateManifest(
            manifest,
            limits: limits,
            chunkSize: header.chunkSize
        )

        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(validated.count)
        var frameIndex: UInt32 = 1

        for (entryIndex, entry) in validated.enumerated() {
            guard entryIndex <= Int(UInt32.max) else {
                throw LibraryArchiveError.tooManyEntries
            }
            var payload = Data()
            payload.reserveCapacity(min(entry.byteCount, header.chunkSize))
            var remaining = entry.byteCount
            var chunkIndex = 0

            while chunkIndex < entry.chunkCount {
                guard frameIndex < UInt32.max else {
                    throw LibraryArchiveError.oversizedArchive
                }
                let expectedLength = min(header.chunkSize, remaining)
                let chunk = try readFrame(
                    reader: &reader,
                    contentKey: contentKey,
                    header: header.encoded,
                    nonceBase: header.nonceBase,
                    frameIndex: frameIndex,
                    frameKind: frameKindEntry,
                    entryIndex: UInt32(entryIndex),
                    chunkIndex: UInt32(chunkIndex),
                    maximumPlaintextLength: header.chunkSize,
                    oversizeError: .oversizedEntry
                )
                guard chunk.count == expectedLength else {
                    throw LibraryArchiveError.sizeMismatch
                }
                payload.append(chunk)
                remaining -= expectedLength
                frameIndex += 1
                chunkIndex += 1
            }

            guard payload.count == entry.byteCount else {
                throw LibraryArchiveError.sizeMismatch
            }
            guard sha256Hex(payload) == entry.sha256 else {
                throw LibraryArchiveError.digestMismatch
            }
            entries.append(ArchiveEntry(
                kind: entry.entryID.kind,
                id: entry.entryID.recordID,
                payload: payload
            ))
        }

        let extra = try reader.readTrailingByte()
        guard extra.isEmpty else {
            throw LibraryArchiveError.trailingData
        }

        return ArchiveContents(entries: entries)
    }

    /// Convenience overload for a passphrase credential (optional fallback).
    static func decode<S: ArchiveByteSource>(
        from source: inout S,
        passphrase: String,
        limits: ArchiveLimits = .default
    ) throws -> ArchiveContents {
        return try decode(from: &source, credential: .passphrase(passphrase), limits: limits)
    }

    // MARK: Writer internals

    private static func writeArchive<S: ArchiveByteSink>(
        manifest: ArchiveManifest,
        payloads: [Data],
        passkeyKey: ArchivePasskeyPRFKey?,
        recoveryKey: ArchiveSyncedRecoveryKey?,
        passphraseFallback: String?,
        to sink: inout S,
        limits: ArchiveLimits,
        material: ArchiveSealingMaterial
    ) throws {
        guard manifest.entries.count == payloads.count else {
            throw LibraryArchiveError.invalidManifest
        }
        try validateLimits(limits)
        let passphraseBytes = try validateKeyInputs(
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphraseFallback
        )
        try validateSealingMaterial(material)

        if passphraseFallback != nil {
            guard limits.minimumKDFIterations <= defaultKDFIterations,
                  defaultKDFIterations <= limits.maximumKDFIterations else {
                throw LibraryArchiveError.invalidLimits
            }
        }

        let slotCount = (passkeyKey == nil ? 0 : 1)
            + (recoveryKey == nil ? 0 : 1)
            + (passphraseFallback == nil ? 0 : 1)
        guard slotCount >= 1, slotCount <= maximumSlotCount else {
            throw LibraryArchiveError.missingKeyPolicy
        }

        let prefix = encodeHeaderPrefix(
            chunkSize: limits.chunkSize,
            archiveID: material.archiveID,
            slotCount: UInt16(slotCount)
        )
        var header = prefix

        if let passkeyKey {
            let kek = derivePasskeyKEK(prfOutput: passkeyKey.prfOutput, archiveID: material.archiveID)
            let slot = try encodeKeySlot(
                kind: slotKindPasskey,
                credential: passkeyKey.credentialID,
                wrapNonce: material.passkeyWrapNonce,
                kek: kek,
                dataKey: material.dataKey,
                prefix: prefix
            )
            header.append(slot)
        }

        if let recoveryKey {
            let kek = deriveRecoveryKEK(secret: recoveryKey.secret, archiveID: material.archiveID)
            let slot = try encodeKeySlot(
                kind: slotKindICloud,
                credential: recoveryKey.reference,
                wrapNonce: material.iCloudWrapNonce,
                kek: kek,
                dataKey: material.dataKey,
                prefix: prefix
            )
            header.append(slot)
        }

        if passphraseFallback != nil, let passphraseBytes = passphraseBytes {
            let masterKey = try deriveMasterKey(
                passphraseBytes: passphraseBytes,
                salt: material.passphraseSalt,
                iterations: defaultKDFIterations
            )
            let kek = derivePassphraseKEK(masterKey: masterKey, archiveID: material.archiveID)
            var credential = Data(uint32BE(defaultKDFIterations))
            credential.append(material.passphraseSalt)
            let slot = try encodeKeySlot(
                kind: slotKindPassphrase,
                credential: credential,
                wrapNonce: material.passphraseWrapNonce,
                kek: kek,
                dataKey: material.dataKey,
                prefix: prefix
            )
            header.append(slot)
        }

        header.append(material.nonceBase)

        let contentKey = deriveContentKey(dataKey: material.dataKey, archiveID: material.archiveID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData: Data
        do {
            manifestData = try encoder.encode(manifest)
        } catch {
            throw LibraryArchiveError.invalidManifest
        }
        guard manifestData.count <= limits.maximumManifestBytes,
              manifestData.count <= Int(UInt32.max) else {
            throw LibraryArchiveError.oversizedArchive
        }

        try sink.write(header)

        let manifestFrame = try sealFrame(
            contentKey: contentKey,
            header: header,
            nonceBase: material.nonceBase,
            frameIndex: 0,
            frameKind: frameKindManifest,
            entryIndex: 0,
            chunkIndex: 0,
            plaintext: manifestData
        )
        try sink.write(manifestFrame)

        var frameIndex: UInt32 = 1
        for (entryIndex, manifestEntry) in manifest.entries.enumerated() {
            guard entryIndex <= Int(UInt32.max) else {
                throw LibraryArchiveError.oversizedArchive
            }
            let payload = payloads[entryIndex]
            guard payload.count == manifestEntry.byteCount,
                  chunkCount(for: payload.count, chunkSize: limits.chunkSize) == manifestEntry.chunkCount else {
                throw LibraryArchiveError.invalidManifest
            }

            var offset = 0
            var chunkIndex = 0
            while offset < payload.count {
                guard frameIndex < UInt32.max else {
                    throw LibraryArchiveError.oversizedArchive
                }
                guard chunkIndex <= Int(UInt32.max) else {
                    throw LibraryArchiveError.oversizedArchive
                }
                let remaining = payload.count - offset
                let take = min(limits.chunkSize, remaining)
                let start = payload.index(payload.startIndex, offsetBy: offset)
                let end = payload.index(start, offsetBy: take)
                let chunk = Data(payload[start..<end])

                let frame = try sealFrame(
                    contentKey: contentKey,
                    header: header,
                    nonceBase: material.nonceBase,
                    frameIndex: frameIndex,
                    frameKind: frameKindEntry,
                    entryIndex: UInt32(entryIndex),
                    chunkIndex: UInt32(chunkIndex),
                    plaintext: chunk
                )
                try sink.write(frame)

                offset += take
                frameIndex += 1
                chunkIndex += 1
            }
        }
    }

    private static func encodeHeaderPrefix(
        chunkSize: Int,
        archiveID: Data,
        slotCount: UInt16
    ) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(headerPrefixLength)
        bytes.append(contentsOf: [UInt8](magic))
        bytes.append(UInt8((formatVersion >> 8) & 0xff))
        bytes.append(UInt8(formatVersion & 0xff))
        bytes.append(keyWrapAlgorithm)
        bytes.append(contentAlgorithm)
        bytes.append(0)
        bytes.append(0)
        bytes.append(contentsOf: uint32BE(UInt32(chunkSize)))
        bytes.append(contentsOf: [UInt8](archiveID))
        bytes.append(contentsOf: uint16BE(slotCount))
        return Data(bytes)
    }

    private static func encodeKeySlot(
        kind: UInt8,
        credential: Data,
        wrapNonce: Data,
        kek: SymmetricKey,
        dataKey: Data,
        prefix: Data
    ) throws -> Data {
        guard !credential.isEmpty, credential.count <= Int(UInt16.max) else {
            throw LibraryArchiveError.invalidKeySlot
        }
        guard dataKey.count == ArchiveSealingMaterial.dataKeyLength else {
            throw LibraryArchiveError.invalidSealingMaterial
        }
        guard wrapNonce.count == wrapNonceLength else {
            throw LibraryArchiveError.invalidSealingMaterial
        }
        let nonce = try makeGCMNonce(wrapNonce)
        let aad = keyWrapAAD(
            prefix: prefix,
            kind: kind,
            flags: 0,
            credential: credential,
            wrapNonce: wrapNonce
        )
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(dataKey, using: kek, nonce: nonce, authenticating: aad)
        } catch {
            throw LibraryArchiveError.encryptionFailed
        }
        guard sealed.ciphertext.count == wrappedCiphertextLength,
              sealed.tag.count == wrappedTagLength else {
            throw LibraryArchiveError.encryptionFailed
        }

        var slot: [UInt8] = []
        slot.reserveCapacity(4 + credential.count + wrapNonce.count + wrappedKeyLength)
        slot.append(kind)
        slot.append(0)
        slot.append(contentsOf: uint16BE(UInt16(credential.count)))
        slot.append(contentsOf: [UInt8](credential))
        slot.append(contentsOf: [UInt8](wrapNonce))
        slot.append(contentsOf: [UInt8](sealed.ciphertext))
        slot.append(contentsOf: [UInt8](sealed.tag))
        return Data(slot)
    }

    private static func sealFrame(
        contentKey: SymmetricKey,
        header: Data,
        nonceBase: Data,
        frameIndex: UInt32,
        frameKind: UInt8,
        entryIndex: UInt32,
        chunkIndex: UInt32,
        plaintext: Data
    ) throws -> Data {
        guard plaintext.count <= Int(UInt32.max) else {
            throw LibraryArchiveError.oversizedArchive
        }
        let nonce = try makeFrameNonce(base: nonceBase, frameIndex: frameIndex)
        let aad = frameAAD(
            header: header,
            frameKind: frameKind,
            entryIndex: entryIndex,
            chunkIndex: chunkIndex,
            plaintextLength: UInt32(plaintext.count)
        )
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(
                plaintext,
                using: contentKey,
                nonce: nonce,
                authenticating: aad
            )
        } catch {
            throw LibraryArchiveError.encryptionFailed
        }
        var frame = Data(uint32BE(UInt32(plaintext.count)))
        frame.append(sealed.ciphertext)
        frame.append(sealed.tag)
        return frame
    }

    // MARK: Reader internals

    private static func readHeader<S: ArchiveByteSource>(
        reader: inout ArchiveReader<S>,
        limits: ArchiveLimits
    ) throws -> ArchiveHeader {
        let prefix = try reader.readExactly(headerPrefixLength)
        let prefixBytes = [UInt8](prefix)

        guard Data(prefixBytes[0..<8]) == magic else {
            throw LibraryArchiveError.invalidMagic
        }
        let version = (UInt16(prefixBytes[8]) << 8) | UInt16(prefixBytes[9])
        guard version == formatVersion else {
            throw LibraryArchiveError.unsupportedFormatVersion(Int(version))
        }
        guard prefixBytes[10] == keyWrapAlgorithm else {
            throw LibraryArchiveError.unsupportedKeyWrap
        }
        guard prefixBytes[11] == contentAlgorithm else {
            throw LibraryArchiveError.unsupportedCipher
        }
        let flags = (UInt16(prefixBytes[12]) << 8) | UInt16(prefixBytes[13])
        guard flags == 0 else {
            throw LibraryArchiveError.unsupportedHeaderFlags
        }
        let chunkSizeRaw = uint32BE(prefixBytes, offset: 14)
        guard chunkSizeRaw > 0, chunkSizeRaw <= UInt32(limits.chunkSize) else {
            throw LibraryArchiveError.unsupportedChunkSize
        }
        let archiveID = Data(prefixBytes[18..<34])
        let slotCount = uint16BE(prefixBytes, offset: 34)
        guard slotCount >= 1, slotCount <= UInt16(maximumSlotCount) else {
            throw LibraryArchiveError.invalidKeySlot
        }

        var headerBytes = prefix
        var slots: [ArchiveKeySlot] = []
        slots.reserveCapacity(Int(slotCount))
        var previousKind: UInt8 = 0

        for _ in 0..<Int(slotCount) {
            let slotHeader = try reader.readExactly(4)
            let slotHeaderBytes = [UInt8](slotHeader)
            let kind = slotHeaderBytes[0]
            let slotFlags = slotHeaderBytes[1]
            let credentialLength = Int(uint16BE(slotHeaderBytes, offset: 2))

            guard slotFlags == 0 else {
                throw LibraryArchiveError.invalidKeySlot
            }
            guard kind > previousKind, kind <= slotKindPassphrase else {
                throw LibraryArchiveError.invalidKeySlot
            }
            switch kind {
            case slotKindPasskey:
                guard credentialLength >= 1, credentialLength <= maximumPasskeyCredentialLength else {
                    throw LibraryArchiveError.invalidKeySlot
                }
            case slotKindICloud:
                guard credentialLength == ArchiveSyncedRecoveryKey.referenceLength else {
                    throw LibraryArchiveError.invalidKeySlot
                }
            case slotKindPassphrase:
                guard credentialLength == passphraseCredentialLength else {
                    throw LibraryArchiveError.invalidKeySlot
                }
            default:
                throw LibraryArchiveError.invalidKeySlot
            }

            let credential = try reader.readExactly(credentialLength)
            if kind == slotKindPassphrase {
                let credentialBytes = [UInt8](credential)
                let iterations = uint32BE(credentialBytes, offset: 0)
                guard iterations >= limits.minimumKDFIterations,
                      iterations <= limits.maximumKDFIterations else {
                    throw LibraryArchiveError.unsupportedKDFParameters
                }
            }
            let wrapNonce = try reader.readExactly(wrapNonceLength)
            let wrappedKey = try reader.readExactly(wrappedKeyLength)

            headerBytes.append(slotHeader)
            headerBytes.append(credential)
            headerBytes.append(wrapNonce)
            headerBytes.append(wrappedKey)
            slots.append(ArchiveKeySlot(
                kind: kind,
                credential: credential,
                wrapNonce: wrapNonce,
                wrappedKey: wrappedKey
            ))
            previousKind = kind
        }

        let nonceBase = try reader.readExactly(ArchiveSealingMaterial.nonceBaseLength)
        headerBytes.append(nonceBase)
        return ArchiveHeader(
            chunkSize: Int(chunkSizeRaw),
            archiveID: archiveID,
            slots: slots,
            nonceBase: nonceBase,
            prefix: prefix,
            encoded: headerBytes
        )
    }

    private static func unlockDataKey(
        header: ArchiveHeader,
        credential: ArchiveUnlockCredential,
        passphraseBytes: [UInt8]?
    ) throws -> Data {
        switch credential {
        case .passkeyPRF(let key):
            guard let slot = header.slots.first(where: {
                $0.kind == slotKindPasskey && $0.credential == key.credentialID
            }) else {
                throw LibraryArchiveError.noMatchingKeySlot
            }
            let kek = derivePasskeyKEK(prfOutput: key.prfOutput, archiveID: header.archiveID)
            return try unwrapDataKey(slot: slot, kek: kek, prefix: header.prefix)

        case .syncedRecoveryKey(let key):
            guard let slot = header.slots.first(where: {
                $0.kind == slotKindICloud && $0.credential == key.reference
            }) else {
                throw LibraryArchiveError.noMatchingKeySlot
            }
            let kek = deriveRecoveryKEK(secret: key.secret, archiveID: header.archiveID)
            return try unwrapDataKey(slot: slot, kek: kek, prefix: header.prefix)

        case .passphrase:
            guard let passphraseBytes else {
                throw LibraryArchiveError.emptyPassphrase
            }
            guard let slot = header.slots.first(where: { $0.kind == slotKindPassphrase }) else {
                throw LibraryArchiveError.noMatchingKeySlot
            }
            let credentialBytes = [UInt8](slot.credential)
            let iterations = uint32BE(credentialBytes, offset: 0)
            let salt = Data(credentialBytes[4..<36])
            let masterKey = try deriveMasterKey(
                passphraseBytes: passphraseBytes,
                salt: salt,
                iterations: iterations
            )
            let kek = derivePassphraseKEK(masterKey: masterKey, archiveID: header.archiveID)
            return try unwrapDataKey(slot: slot, kek: kek, prefix: header.prefix)
        }
    }

    private static func unwrapDataKey(
        slot: ArchiveKeySlot,
        kek: SymmetricKey,
        prefix: Data
    ) throws -> Data {
        guard slot.wrapNonce.count == wrapNonceLength,
              slot.wrappedKey.count == wrappedKeyLength else {
            throw LibraryArchiveError.invalidKeySlot
        }
        let wrappedBytes = [UInt8](slot.wrappedKey)
        let ciphertext = Data(wrappedBytes[0..<wrappedCiphertextLength])
        let tag = Data(wrappedBytes[wrappedCiphertextLength..<wrappedKeyLength])
        let aad = keyWrapAAD(
            prefix: prefix,
            kind: slot.kind,
            flags: 0,
            credential: slot.credential,
            wrapNonce: slot.wrapNonce
        )
        do {
            let nonce = try AES.GCM.Nonce(data: slot.wrapNonce)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: kek, authenticating: aad)
        } catch {
            throw LibraryArchiveError.authenticationFailed
        }
    }

    private static func readFrame<S: ArchiveByteSource>(
        reader: inout ArchiveReader<S>,
        contentKey: SymmetricKey,
        header: Data,
        nonceBase: Data,
        frameIndex: UInt32,
        frameKind: UInt8,
        entryIndex: UInt32,
        chunkIndex: UInt32,
        maximumPlaintextLength: Int,
        oversizeError: LibraryArchiveError
    ) throws -> Data {
        let lengthBytes = [UInt8](try reader.readExactly(4))
        let plaintextLength = uint32BE(lengthBytes, offset: 0)
        guard maximumPlaintextLength >= 0,
              Int(plaintextLength) <= maximumPlaintextLength else {
            throw oversizeError
        }
        let ciphertext = try reader.readExactly(Int(plaintextLength))
        let tag = try reader.readExactly(16)
        let nonce = try makeFrameNonce(base: nonceBase, frameIndex: frameIndex)
        let aad = frameAAD(
            header: header,
            frameKind: frameKind,
            entryIndex: entryIndex,
            chunkIndex: chunkIndex,
            plaintextLength: plaintextLength
        )
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: contentKey, authenticating: aad)
        } catch {
            throw LibraryArchiveError.authenticationFailed
        }
    }

    private static func validateManifest(
        _ manifest: ArchiveManifest,
        limits: ArchiveLimits,
        chunkSize: Int
    ) throws -> [ValidatedManifestEntry] {
        var result: [ValidatedManifestEntry] = []
        result.reserveCapacity(manifest.entries.count)
        var previousName: String?
        var seenIDs = Set<UUID>()
        var totalPlaintext = 0

        for wire in manifest.entries {
            guard let entryID = ArchiveEntryID.parse(wire.name) else {
                throw LibraryArchiveError.invalidEntryName
            }
            let canonicalName = entryID.canonicalName
            guard wire.byteCount >= 0, wire.chunkCount >= 0 else {
                throw LibraryArchiveError.invalidManifest
            }
            guard wire.byteCount <= limits.maximumEntryBytes else {
                throw LibraryArchiveError.oversizedEntry
            }
            let expectedChunks = chunkCount(for: wire.byteCount, chunkSize: chunkSize)
            guard expectedChunks <= Int(UInt32.max),
                  wire.chunkCount == expectedChunks else {
                throw LibraryArchiveError.invalidManifest
            }
            guard isLowercaseHexSHA256(wire.sha256) else {
                throw LibraryArchiveError.invalidManifest
            }
            if let previousName {
                if canonicalName == previousName {
                    throw LibraryArchiveError.duplicateEntryName
                }
                guard canonicalName > previousName else {
                    throw LibraryArchiveError.invalidManifest
                }
            }
            guard seenIDs.insert(entryID.recordID).inserted else {
                throw LibraryArchiveError.duplicateEntryID
            }
            guard wire.byteCount <= limits.maximumTotalPlaintextBytes - totalPlaintext else {
                throw LibraryArchiveError.oversizedArchive
            }
            totalPlaintext += wire.byteCount
            previousName = canonicalName
            result.append(ValidatedManifestEntry(
                entryID: entryID,
                byteCount: wire.byteCount,
                sha256: wire.sha256,
                chunkCount: wire.chunkCount
            ))
        }
        return result
    }

    // MARK: Credential, policy and limit validation

    private static func validateKeyInputs(
        passkeyKey: ArchivePasskeyPRFKey?,
        recoveryKey: ArchiveSyncedRecoveryKey?,
        passphraseFallback: String?
    ) throws -> [UInt8]? {
        guard passkeyKey != nil || recoveryKey != nil || passphraseFallback != nil else {
            throw LibraryArchiveError.missingKeyPolicy
        }
        if let passkeyKey {
            guard isValidPasskeyKey(passkeyKey) else {
                throw LibraryArchiveError.invalidPasskeyKey
            }
        }
        if let recoveryKey {
            guard isValidRecoveryKey(recoveryKey) else {
                throw LibraryArchiveError.invalidRecoveryKey
            }
        }
        if let passphraseFallback {
            return try validatePassphrase(passphraseFallback)
        }
        return nil
    }

    /// Validates the credential shape; returns validated UTF-8 passphrase
    /// bytes only for `.passphrase`.
    private static func validateCredentialShape(
        _ credential: ArchiveUnlockCredential
    ) throws -> [UInt8]? {
        switch credential {
        case .passkeyPRF(let key):
            guard isValidPasskeyKey(key) else {
                throw LibraryArchiveError.invalidPasskeyKey
            }
            return nil
        case .syncedRecoveryKey(let key):
            guard isValidRecoveryKey(key) else {
                throw LibraryArchiveError.invalidRecoveryKey
            }
            return nil
        case .passphrase(let passphrase):
            return try validatePassphrase(passphrase)
        }
    }

    private static func isValidPasskeyKey(_ key: ArchivePasskeyPRFKey) -> Bool {
        !key.credentialID.isEmpty
            && key.credentialID.count <= maximumPasskeyCredentialLength
            && key.prfOutput.count == ArchivePasskeyPRFKey.prfOutputLength
    }

    private static func isValidRecoveryKey(_ key: ArchiveSyncedRecoveryKey) -> Bool {
        key.reference.count == ArchiveSyncedRecoveryKey.referenceLength
            && key.secret.count == ArchiveSyncedRecoveryKey.secretLength
    }

    private static func validatePassphrase(_ passphrase: String) throws -> [UInt8] {
        let bytes = Array(passphrase.utf8)
        guard !bytes.isEmpty else {
            throw LibraryArchiveError.emptyPassphrase
        }
        guard bytes.count <= maximumPassphraseBytes else {
            throw LibraryArchiveError.passphraseTooLong
        }
        return bytes
    }

    private static func validateSealingMaterial(_ material: ArchiveSealingMaterial) throws {
        guard material.archiveID.count == ArchiveSealingMaterial.archiveIDLength,
              material.dataKey.count == ArchiveSealingMaterial.dataKeyLength,
              material.nonceBase.count == ArchiveSealingMaterial.nonceBaseLength,
              material.passphraseSalt.count == ArchiveSealingMaterial.passphraseSaltLength,
              material.passkeyWrapNonce.count == wrapNonceLength,
              material.iCloudWrapNonce.count == wrapNonceLength,
              material.passphraseWrapNonce.count == wrapNonceLength else {
            throw LibraryArchiveError.invalidSealingMaterial
        }
    }

    private static func validateLimits(_ limits: ArchiveLimits) throws {
        guard limits.chunkSize > 0,
              limits.chunkSize <= 4 * 1024 * 1024,
              limits.maximumArchiveBytes >= 0,
              limits.maximumManifestBytes >= 0,
              limits.maximumManifestBytes <= Int(UInt32.max),
              limits.maximumEntryBytes >= 0,
              limits.maximumEntryBytes <= Int(UInt32.max),
              limits.maximumTotalPlaintextBytes >= 0,
              limits.maximumEntryCount >= 0,
              limits.minimumKDFIterations >= 1,
              limits.minimumKDFIterations <= limits.maximumKDFIterations,
              limits.maximumKDFIterations <= 10_000_000 else {
            throw LibraryArchiveError.invalidLimits
        }
    }

    // MARK: Header, KDF and AEAD helpers

    private static func deriveMasterKey(
        passphraseBytes: [UInt8],
        salt: Data,
        iterations: UInt32
    ) throws -> SymmetricKey {
        let password = passphraseBytes.map { Int8(bitPattern: $0) }
        let saltBytes = [UInt8](salt)
        guard !password.isEmpty, !saltBytes.isEmpty else {
            throw LibraryArchiveError.keyDerivationFailed
        }
        var derived = [UInt8](repeating: 0, count: derivedKeyLength)
        let status: Int32 = derived.withUnsafeMutableBufferPointer { outBuffer in
            password.withUnsafeBufferPointer { passwordBuffer in
                saltBytes.withUnsafeBufferPointer { saltBuffer in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBuffer.baseAddress!,
                        passwordBuffer.count,
                        saltBuffer.baseAddress!,
                        saltBuffer.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        outBuffer.baseAddress!,
                        outBuffer.count
                    )
                }
            }
        }
        guard status == Int32(kCCSuccess) else {
            throw LibraryArchiveError.keyDerivationFailed
        }
        return SymmetricKey(data: Data(derived))
    }

    private static func derivePasskeyKEK(prfOutput: Data, archiveID: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: prfOutput),
            salt: archiveID,
            info: passkeyKeyWrapInfo,
            outputByteCount: derivedKeyLength
        )
    }

    private static func deriveRecoveryKEK(secret: Data, archiveID: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: archiveID,
            info: iCloudKeyWrapInfo,
            outputByteCount: derivedKeyLength
        )
    }

    private static func derivePassphraseKEK(masterKey: SymmetricKey, archiveID: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: archiveID,
            info: passphraseKeyWrapInfo,
            outputByteCount: derivedKeyLength
        )
    }

    private static func deriveContentKey(dataKey: Data, archiveID: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: dataKey),
            salt: archiveID,
            info: contentKeyInfo,
            outputByteCount: derivedKeyLength
        )
    }

    private static func makeGCMNonce(_ data: Data) throws -> AES.GCM.Nonce {
        guard data.count == wrapNonceLength else {
            throw LibraryArchiveError.invalidSealingMaterial
        }
        do {
            return try AES.GCM.Nonce(data: data)
        } catch {
            throw LibraryArchiveError.invalidSealingMaterial
        }
    }

    private static func makeFrameNonce(base: Data, frameIndex: UInt32) throws -> AES.GCM.Nonce {
        let baseBytes = [UInt8](base)
        guard baseBytes.count == ArchiveSealingMaterial.nonceBaseLength else {
            throw LibraryArchiveError.invalidSealingMaterial
        }
        var bytes = baseBytes
        let indexBytes = uint32BE(frameIndex)
        for index in 0..<4 {
            bytes[8 + index] ^= indexBytes[index]
        }
        do {
            return try AES.GCM.Nonce(data: Data(bytes))
        } catch {
            throw LibraryArchiveError.invalidSealingMaterial
        }
    }

    private static func keyWrapAAD(
        prefix: Data,
        kind: UInt8,
        flags: UInt8,
        credential: Data,
        wrapNonce: Data
    ) -> Data {
        var bytes = [UInt8](keyWrapAADDomain)
        bytes.append(contentsOf: [UInt8](prefix))
        bytes.append(kind)
        bytes.append(flags)
        bytes.append(contentsOf: uint16BE(UInt16(credential.count)))
        bytes.append(contentsOf: [UInt8](credential))
        bytes.append(contentsOf: [UInt8](wrapNonce))
        return Data(bytes)
    }

    private static func frameAAD(
        header: Data,
        frameKind: UInt8,
        entryIndex: UInt32,
        chunkIndex: UInt32,
        plaintextLength: UInt32
    ) -> Data {
        var bytes = [UInt8](contentAADDomain)
        bytes.append(contentsOf: [UInt8](header))
        bytes.append(frameKind)
        bytes.append(contentsOf: uint32BE(entryIndex))
        bytes.append(contentsOf: uint32BE(chunkIndex))
        bytes.append(contentsOf: uint32BE(plaintextLength))
        return Data(bytes)
    }

    // MARK: Byte and validation helpers

    private static func uint16BE(_ value: UInt16) -> [UInt8] {
        [
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
    }

    private static func uint32BE(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
    }

    private static func uint16BE(_ bytes: [UInt8], offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func uint32BE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func chunkCount(for byteCount: Int, chunkSize: Int) -> Int {
        guard byteCount > 0 else { return 0 }
        return (byteCount - 1) / chunkSize + 1
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        let hexDigits = Array("0123456789abcdef".utf8)
        var output: [UInt8] = []
        output.reserveCapacity(SHA256Digest.byteCount * 2)
        for byte in digest {
            output.append(hexDigits[Int(byte >> 4)])
            output.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func isLowercaseHexSHA256(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 64 else { return false }
        for byte in bytes {
            let isDigit = byte >= 48 && byte <= 57
            let isLowerHex = byte >= 97 && byte <= 102
            guard isDigit || isLowerHex else { return false }
        }
        return true
    }
}

// MARK: - Bounded reader

private struct ArchiveReader<S: ArchiveByteSource> {
    private var source: S
    private let limit: Int
    private var bytesRead: Int = 0

    init(source: S, limit: Int) {
        self.source = source
        self.limit = limit
    }

    mutating func readUpTo(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        guard count <= limit - bytesRead else {
            throw LibraryArchiveError.oversizedArchive
        }
        let chunk = try source.read(upTo: count)
        guard chunk.count <= count else {
            throw LibraryArchiveError.malformedArchive
        }
        bytesRead += chunk.count
        return chunk
    }

    mutating func readExactly(_ count: Int) throws -> Data {
        guard count >= 0 else {
            throw LibraryArchiveError.malformedArchive
        }
        if count == 0 { return Data() }
        guard count <= limit - bytesRead else {
            throw LibraryArchiveError.oversizedArchive
        }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            let chunk = try readUpTo(count - result.count)
            if chunk.isEmpty {
                throw LibraryArchiveError.truncatedArchive
            }
            result.append(chunk)
        }
        return result
    }

    /// Reads at most one byte to prove EOF without rejecting a valid archive
    /// whose total size is exactly `limit`.
    mutating func readTrailingByte() throws -> Data {
        if bytesRead >= limit {
            let chunk = try source.read(upTo: 1)
            guard chunk.count <= 1 else {
                throw LibraryArchiveError.malformedArchive
            }
            if chunk.isEmpty { return Data() }
            throw LibraryArchiveError.oversizedArchive
        }
        return try readUpTo(1)
    }
}
