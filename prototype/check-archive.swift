import Foundation

// Standalone host checks for the Wave D2 protected archive service (format v2:
// passkey PRF / synced iCloud Keychain recovery key / optional passphrase).
//
// Foundation-only harness: it does not import SwiftUI, LocalAuthentication,
// AuthenticationServices, SQLite or any app store file. LibraryArchive.swift
// supplies the CryptoKit / CommonCrypto implementation. Run on a Mac with:
//
//   xcrun swiftc -parse-as-library -D DEBUG \
//     prototype/LibraryArchive.swift prototype/check-archive.swift \
//     -o /tmp/hootz-check-archive
//   /tmp/hootz-check-archive
//
// `-D DEBUG` is required only for the test-only unchecked manifest writer used
// to build validly authenticated negative fixtures (path-like names,
// duplicate IDs, unsorted manifests). Golden vectors use fixed archiveID,
// data key, salt and nonce material and are never production inputs. The
// "iCloud" and "second phone" cases below use injected recovery credentials;
// they prove the archive format and key-slot policy, not the Apple account or
// Keychain sync transport.

@main
struct CheckArchive {
    // MARK: - Golden constants

    // Golden vector 1: passkey PRF + synced iCloud recovery + passphrase slots,
    // one note entry. Fixed material; 552 bytes total (308-byte header).
    static let goldenPassphrase = "hootz-golden-passphrase-2026"
    static let goldenPasskeyKey = ArchivePasskeyPRFKey(
        credentialID: rangeBytes(0x01, 16),
        prfOutput: rangeBytes(0x11, 32)
    )
    static let goldenRecoveryKey = ArchiveSyncedRecoveryKey(
        reference: rangeBytes(0x31, 16),
        secret: rangeBytes(0x41, 32)
    )
    static let goldenMaterial = ArchiveSealingMaterial(
        archiveID: rangeBytes(0x61, 16),
        dataKey: rangeBytes(0x71, 32),
        nonceBase: rangeBytes(0xA0, 12),
        passphraseSalt: rangeBytes(0xB0, 32),
        passkeyWrapNonce: rangeBytes(0xD0, 12),
        iCloudWrapNonce: rangeBytes(0xE0, 12),
        passphraseWrapNonce: rangeBytes(0xF0, 12)
    )
    static let goldenEntry = ArchiveEntry(
        kind: .note,
        id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!,
        payload: Data("Hootz archive golden vector v2\n".utf8)
    )
    static let goldenHex = """
    485a415243484956000201010000001000006162636465666768696a6b6c6d6e6f70000301000010010203040506
    0708090a0b0c0d0e0f10d0d1d2d3d4d5d6d7d8d9dadb45782e35bc8f2d10ebea7e25556c1729bfd701ba101323af
    2300e027fdcf2058a9cc0a42466ffeb4776a33752b9542ca020000103132333435363738393a3b3c3d3e3f40e0e1
    e2e3e4e5e6e7e8e9eaebbe2761dcee945d40c6bf9879864b40d7c1bf3f00baa007efe1a7adb260d9081c22196aa7
    244172ba78beb46e20ac2f7803000024000927c0b0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7c8c9
    cacbcccdcecff0f1f2f3f4f5f6f7f8f9fafb2d56af86f2bcee3483ea6528be2048c06973ef55559cbf6b03cb77c3
    fc5184f90eb2eef9aa752b0ab8d8da1a30990036a0a1a2a3a4a5a6a7a8a9aaab000000addb8baacc488d3247d8b9
    ad3ed352fe413d136c509db2c107ff573b15b87209a17deb219e348c553ade2dfbcf6e582c17b6785f9b039bb584
    9a3232b3085be6c4875f40ad84cecb1304e64460905f3a7f0f1f56e84f5e96ff0a7c2df29c02c48284fecca84582
    5cbb5cef934da279666c24777f62aaebad562a032d32cc23c153c16ab7761939dd6757feb1ecf39dfd6fe0fbe93b
    93409287a99e388405cbd8c52dd600a4e8f50b0c48520d160b21f8ac539d82cbac32f6513b75b682730000001f05
    1ab9e60756ca9a659afe7d696baeb0722fe02e49e32b8add670a067ddcedca60be8e5ba159e3f07aea5586d262b8
    """

    // Golden vector 2: synced iCloud recovery slot only, empty snapshot.
    // 162 bytes total (128-byte header).
    static let emptyRecoveryKey = ArchiveSyncedRecoveryKey(
        reference: rangeBytes(0x21, 16),
        secret: rangeBytes(0x31, 32)
    )
    static let emptyMaterial = ArchiveSealingMaterial(
        archiveID: rangeBytes(0x51, 16),
        dataKey: rangeBytes(0x61, 32),
        nonceBase: rangeBytes(0x90, 12),
        passphraseSalt: rangeBytes(0xA1, 32),
        passkeyWrapNonce: rangeBytes(0xC1, 12),
        iCloudWrapNonce: rangeBytes(0xD1, 12),
        passphraseWrapNonce: rangeBytes(0xE1, 12)
    )
    static let emptyGoldenHex = """
    485a415243484956000201010000001000005152535455565758595a5b5c5d5e5f60000102000010212223242526
    2728292a2b2c2d2e2f30d1d2d3d4d5d6d7d8d9dadbdc158957232388aafbec712a0912ff1d84827f86f8473fbc84
    bd9ed09b5f8327640362c6904142cd844bf106c3cac1686d909192939495969798999a9b0000000ed4c1f8452711
    2af2d7a57bf0ba530ca35e6749819d8dff7da93051841701
    """

    /// Synced recovery key reused across crafted fixtures; each fixture has
    /// distinct archive material, so KEKs and nonces are distinct.
    static let rawRecoveryKey = ArchiveSyncedRecoveryKey(
        reference: rangeBytes(0xE1, 16),
        secret: rangeBytes(0xF1, 32)
    )

    static func main() throws {
        let checker = Checker()
        try run(checker)
        if checker.failures.isEmpty {
            print("Library archive checks passed: \(checker.count)/\(checker.count) (v2 golden vectors, passkey/iCloud/passphrase key slots, synthetic round-trip, negative parser cases).")
        } else {
            for failure in checker.failures {
                print("FAIL: \(failure)")
            }
            throw CheckFailure(failed: checker.failures.count, total: checker.count)
        }
    }

    // MARK: - Checks

    private static func run(_ checker: Checker) throws {
        let golden = hexData(goldenHex)
        let emptyGolden = hexData(emptyGoldenHex)

        // 1. Golden vectors: exact bytes and independent decode through every
        //    key slot.
        var goldenSink = DataArchiveByteSink()
        try LibraryArchive.encode(
            ArchiveContents(entries: [goldenEntry]),
            passkeyKey: goldenPasskeyKey,
            recoveryKey: goldenRecoveryKey,
            passphraseFallback: goldenPassphrase,
            to: &goldenSink,
            sealingMaterial: goldenMaterial
        )
        checker.check(goldenSink.data == golden, "golden vector: encoded bytes match the fixed 552-byte v2 vector")

        let expectedGolden = ArchiveContents(entries: [goldenEntry])
        let goldenCredentials: [(String, ArchiveUnlockCredential)] = [
            ("passkey PRF", .passkeyPRF(goldenPasskeyKey)),
            ("synced iCloud recovery key", .syncedRecoveryKey(goldenRecoveryKey)),
            ("optional passphrase fallback", .passphrase(goldenPassphrase))
        ]
        for (label, credential) in goldenCredentials {
            let decoded = try decodeArchive(golden, credential: credential)
            checker.check(decoded == expectedGolden, "golden vector: \(label) unlocks the known entry")
        }

        var emptySink = DataArchiveByteSink()
        try LibraryArchive.encode(
            ArchiveContents(entries: []),
            recoveryKey: emptyRecoveryKey,
            to: &emptySink,
            sealingMaterial: emptyMaterial
        )
        checker.check(emptySink.data == emptyGolden, "empty golden vector: encoded bytes match the fixed 162-byte iCloud-only vector")
        let decodedEmpty = try decodeArchive(emptyGolden, credential: .syncedRecoveryKey(emptyRecoveryKey))
        checker.check(decodedEmpty.entries.isEmpty, "empty golden vector: unlocks to an empty snapshot")

        let goldenLayout = headerLayout(in: golden)
        let emptyLayout = headerLayout(in: emptyGolden)
        checker.check(
            goldenLayout.headerLength == 308
                && goldenLayout.slotCount == 3
                && goldenLayout.passphraseCredentialOffset != nil,
            "golden fixture: header has three key slots (308 bytes)"
        )
        checker.check(
            emptyLayout.headerLength == 128 && emptyLayout.slotCount == 1,
            "empty golden fixture: header has one iCloud recovery slot (128 bytes)"
        )

        // Frame boundaries derived from the golden layout, not magic offsets.
        let manifestLength = uint32BE(in: golden, at: goldenLayout.headerLength)
        let entryFrameStart = goldenLayout.headerLength + 4 + manifestLength + 16
        checker.check(manifestLength > 0, "golden fixture: manifest frame has a positive length")
        checker.check(entryFrameStart + 4 + 31 + 16 == golden.count, "golden fixture: entry frame ends at archive end")
        let firstSlotCredentialLength = Int(uint16BE(in: golden, at: goldenLayout.firstSlotOffset + 2))
        let firstSlotWrappedKeyOffset = goldenLayout.firstSlotOffset + 4 + firstSlotCredentialLength + 12
        let wrappedTagLastByte = firstSlotWrappedKeyOffset + 48 - 1
        let passphraseCredentialOffset = goldenLayout.passphraseCredentialOffset!

        // 2. Recovery-factor failures and fail-closed key policy.
        checker.checkThrows(.authenticationFailed, "wrong passphrase fallback is rejected") {
            _ = try decodeArchive(golden, credential: .passphrase("wrong-passphrase"))
        }
        let wrongPasskey = ArchivePasskeyPRFKey(
            credentialID: goldenPasskeyKey.credentialID,
            prfOutput: rangeBytes(0x12, 32)
        )
        checker.checkThrows(.authenticationFailed, "wrong passkey PRF output for a known credential ID is rejected") {
            _ = try decodeArchive(golden, credential: .passkeyPRF(wrongPasskey))
        }
        let unknownPasskey = ArchivePasskeyPRFKey(
            credentialID: rangeBytes(0x02, 16),
            prfOutput: goldenPasskeyKey.prfOutput
        )
        checker.checkThrows(.noMatchingKeySlot, "unknown passkey credential ID is rejected as no matching slot") {
            _ = try decodeArchive(golden, credential: .passkeyPRF(unknownPasskey))
        }
        let wrongRecovery = ArchiveSyncedRecoveryKey(
            reference: goldenRecoveryKey.reference,
            secret: rangeBytes(0x42, 32)
        )
        checker.checkThrows(.authenticationFailed, "wrong synced recovery secret for a known reference is rejected") {
            _ = try decodeArchive(golden, credential: .syncedRecoveryKey(wrongRecovery))
        }
        let unknownRecovery = ArchiveSyncedRecoveryKey(
            reference: rangeBytes(0x32, 16),
            secret: goldenRecoveryKey.secret
        )
        checker.checkThrows(.noMatchingKeySlot, "unknown synced recovery reference is rejected as no matching slot") {
            _ = try decodeArchive(golden, credential: .syncedRecoveryKey(unknownRecovery))
        }
        checker.checkThrows(.noMatchingKeySlot, "iCloud-only archive rejects a passphrase credential") {
            _ = try decodeArchive(emptyGolden, credential: .passphrase(goldenPassphrase))
        }
        checker.checkThrows(.noMatchingKeySlot, "iCloud-only archive rejects an unregistered passkey") {
            _ = try decodeArchive(emptyGolden, credential: .passkeyPRF(goldenPasskeyKey))
        }
        checker.checkThrows(.noMatchingKeySlot, "iCloud-only archive rejects a mismatched recovery reference") {
            _ = try decodeArchive(emptyGolden, credential: .syncedRecoveryKey(goldenRecoveryKey))
        }
        checker.checkThrows(.emptyPassphrase, "empty passphrase credential is rejected") {
            _ = try decodeArchive(golden, credential: .passphrase(""))
        }
        checker.checkThrows(.emptyPassphrase, "explicit empty passphrase fallback is rejected on encode") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                recoveryKey: goldenRecoveryKey,
                passphraseFallback: "",
                material: goldenMaterial
            )
        }
        checker.checkThrows(.missingKeyPolicy, "encode without any recovery factor is rejected") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                material: goldenMaterial
            )
        }
        let badPasskey = ArchivePasskeyPRFKey(
            credentialID: goldenPasskeyKey.credentialID,
            prfOutput: rangeBytes(0x21, 31)
        )
        checker.checkThrows(.invalidPasskeyKey, "invalid passkey PRF output length is rejected on encode") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                passkeyKey: badPasskey,
                recoveryKey: goldenRecoveryKey,
                material: goldenMaterial
            )
        }
        let badRecovery = ArchiveSyncedRecoveryKey(
            reference: rangeBytes(0x31, 15),
            secret: goldenRecoveryKey.secret
        )
        checker.checkThrows(.invalidRecoveryKey, "invalid synced recovery reference length is rejected on encode") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                passkeyKey: goldenPasskeyKey,
                recoveryKey: badRecovery,
                material: goldenMaterial
            )
        }
        let badMaterial = ArchiveSealingMaterial(
            archiveID: goldenMaterial.archiveID,
            dataKey: rangeBytes(0x71, 31),
            nonceBase: goldenMaterial.nonceBase,
            passphraseSalt: goldenMaterial.passphraseSalt,
            passkeyWrapNonce: goldenMaterial.passkeyWrapNonce,
            iCloudWrapNonce: goldenMaterial.iCloudWrapNonce,
            passphraseWrapNonce: goldenMaterial.passphraseWrapNonce
        )
        checker.checkThrows(.invalidSealingMaterial, "invalid data-key length in sealing material is rejected") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                recoveryKey: goldenRecoveryKey,
                material: badMaterial
            )
        }

        // 3. Bit flips in header key material, wrapped data key, frame nonce
        //    base, manifest ciphertext, entry ciphertext and entry tag.
        checker.checkThrows(.authenticationFailed, "bit flip in archiveID is rejected") {
            _ = try decodeArchive(
                flippingByte(golden, at: 18),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.authenticationFailed, "bit flip in the wrapped data-key tag is rejected") {
            _ = try decodeArchive(
                flippingByte(golden, at: wrappedTagLastByte),
                credential: .passkeyPRF(goldenPasskeyKey)
            )
        }
        checker.checkThrows(.authenticationFailed, "bit flip in the frame nonce base is rejected") {
            _ = try decodeArchive(
                flippingByte(golden, at: goldenLayout.headerLength - 12),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.authenticationFailed, "bit flip in manifest ciphertext is rejected") {
            _ = try decodeArchive(
                flippingByte(golden, at: goldenLayout.headerLength + 4 + manifestLength / 2),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.authenticationFailed, "bit flip in entry ciphertext is rejected") {
            _ = try decodeArchive(
                flippingByte(golden, at: entryFrameStart + 4 + 3),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.authenticationFailed, "bit flip in entry authentication tag is rejected") {
            _ = try decodeArchive(
                flippingByte(golden, at: golden.count - 1),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }

        // 4. Truncation and trailing data.
        checker.checkThrows(.truncatedArchive, "truncated header prefix is rejected") {
            _ = try decodeArchive(Data(golden.prefix(20)), credential: .syncedRecoveryKey(goldenRecoveryKey))
        }
        checker.checkThrows(.truncatedArchive, "truncated key slot is rejected") {
            _ = try decodeArchive(Data(golden.prefix(50)), credential: .syncedRecoveryKey(goldenRecoveryKey))
        }
        checker.checkThrows(.truncatedArchive, "archive missing its last byte is rejected") {
            _ = try decodeArchive(Data(golden.dropLast()), credential: .syncedRecoveryKey(goldenRecoveryKey))
        }
        checker.checkThrows(.truncatedArchive, "truncated empty archive is rejected") {
            _ = try decodeArchive(Data(emptyGolden.dropLast()), credential: .syncedRecoveryKey(emptyRecoveryKey))
        }
        checker.checkThrows(.trailingData, "trailing byte after the last frame is rejected") {
            _ = try decodeArchive(
                appendingByte(golden, 0x00),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }

        // 5. Header identity, algorithm, flags, chunk size, slot table, KDF
        //    bounds and newer schema.
        checker.checkThrows(.invalidMagic, "invalid magic is rejected") {
            _ = try decodeArchive(flippingByte(golden, at: 0), credential: .syncedRecoveryKey(goldenRecoveryKey))
        }
        checker.checkThrows(.unsupportedFormatVersion(3), "newer format version 3 is rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 8, [0x00, 0x03]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedFormatVersion(1), "superseded format version 1 is rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 8, [0x00, 0x01]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedKeyWrap, "unsupported key-wrap algorithm is rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 10, [0x02]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedCipher, "unsupported content cipher is rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 11, [0x02]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedHeaderFlags, "nonzero reserved header flags are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 12, [0x00, 0x01]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedChunkSize, "zero chunk size is rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 14, [0x00, 0x00, 0x00, 0x00]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedChunkSize, "chunk size above the decoder ceiling is rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 14, [0x00, 0x20, 0x00, 0x00]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.invalidKeySlot, "zero key slots are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 34, [0x00, 0x00]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.invalidKeySlot, "more than three key slots are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: 34, [0x00, 0x04]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.invalidKeySlot, "duplicate or unsorted key slot kinds are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: goldenLayout.firstSlotOffset, [0x02]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.invalidKeySlot, "nonzero key slot flags are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: goldenLayout.firstSlotOffset + 1, [0x01]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedKDFParameters, "passphrase slot KDF iterations below the floor are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: passphraseCredentialOffset, [0x00, 0x00, 0x00, 0x01]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }
        checker.checkThrows(.unsupportedKDFParameters, "passphrase slot KDF iterations above the ceiling are rejected") {
            _ = try decodeArchive(
                settingBytes(golden, at: passphraseCredentialOffset, [0x00, 0x98, 0x96, 0x81]),
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
        }

        // 6. Oversize, count and manifest ceilings.
        checker.checkThrows(.oversizedEntry, "decoder rejects an entry over the entry-size limit") {
            _ = try decodeArchive(
                golden,
                credential: .syncedRecoveryKey(goldenRecoveryKey),
                limits: ArchiveLimits(maximumEntryBytes: 10)
            )
        }
        checker.checkThrows(.oversizedArchive, "decoder rejects an archive over the archive-byte limit") {
            _ = try decodeArchive(
                golden,
                credential: .syncedRecoveryKey(goldenRecoveryKey),
                limits: ArchiveLimits(maximumArchiveBytes: golden.count - 1)
            )
        }
        checker.checkThrows(.oversizedArchive, "decoder rejects a limit smaller than the header") {
            _ = try decodeArchive(
                golden,
                credential: .syncedRecoveryKey(goldenRecoveryKey),
                limits: ArchiveLimits(maximumArchiveBytes: 10)
            )
        }
        checker.checkThrows(.oversizedArchive, "decoder rejects a manifest over the manifest-size limit") {
            _ = try decodeArchive(
                golden,
                credential: .syncedRecoveryKey(goldenRecoveryKey),
                limits: ArchiveLimits(maximumManifestBytes: 10)
            )
        }
        checker.checkThrows(.oversizedEntry, "encoder rejects an entry over the entry-size limit") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                recoveryKey: goldenRecoveryKey,
                limits: ArchiveLimits(maximumEntryBytes: 10),
                material: goldenMaterial
            )
        }
        checker.checkThrows(.tooManyEntries, "encoder rejects a snapshot over the entry-count limit") {
            _ = try encodeToData(
                ArchiveContents(entries: [goldenEntry]),
                recoveryKey: goldenRecoveryKey,
                limits: ArchiveLimits(maximumEntryCount: 0),
                material: goldenMaterial
            )
        }
        checker.checkThrows(.invalidLimits, "invalid zero chunk-size limit is rejected") {
            _ = try decodeArchive(
                golden,
                credential: .syncedRecoveryKey(goldenRecoveryKey),
                limits: ArchiveLimits(chunkSize: 0)
            )
        }

        // 7. Reordered frames and reordered manifests.
        let reorderID1 = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
        let reorderID2 = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
        let reorderEntries = [
            ArchiveEntry(kind: .note, id: reorderID1, payload: Data(repeating: 0x41, count: 48)),
            ArchiveEntry(kind: .note, id: reorderID2, payload: Data(repeating: 0x42, count: 48))
        ]
        let reorderArchive = try encodeToData(
            ArchiveContents(entries: reorderEntries),
            recoveryKey: rawRecoveryKey,
            material: testMaterial(seed: 0x36)
        )
        let reorderLayout = headerLayout(in: reorderArchive)
        let reorderManifestLength = uint32BE(in: reorderArchive, at: reorderLayout.headerLength)
        let reorderFrameSize = 4 + 48 + 16
        let reorderEntryStart = reorderLayout.headerLength + 4 + reorderManifestLength + 16
        checker.check(
            reorderEntryStart + reorderFrameSize * 2 == reorderArchive.count,
            "reorder fixture: two equal-sized entry frames follow the manifest"
        )
        var reorderBytes = [UInt8](reorderArchive)
        let firstFrame = Array(reorderBytes[reorderEntryStart..<(reorderEntryStart + reorderFrameSize)])
        let secondStart = reorderEntryStart + reorderFrameSize
        let secondFrame = Array(reorderBytes[secondStart..<(secondStart + reorderFrameSize)])
        reorderBytes.replaceSubrange(
            reorderEntryStart..<(reorderEntryStart + reorderFrameSize),
            with: secondFrame
        )
        reorderBytes.replaceSubrange(secondStart..<(secondStart + reorderFrameSize), with: firstFrame)
        let reorderedArchive = Data(reorderBytes)
        checker.checkThrows(.authenticationFailed, "swapped entry frames are rejected") {
            _ = try decodeArchive(reorderedArchive, credential: .syncedRecoveryKey(rawRecoveryKey))
        }

        let sortID1 = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
        let sortID2 = UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!
        let sortName1 = ArchiveEntryID(kind: .note, recordID: sortID1).canonicalName
        let sortName2 = ArchiveEntryID(kind: .note, recordID: sortID2).canonicalName
        let unsortedArchive = try encodeRawToData(
            [
                (name: sortName2, payload: Data("second".utf8)),
                (name: sortName1, payload: Data("first".utf8))
            ],
            recoveryKey: rawRecoveryKey,
            material: testMaterial(seed: 0x35)
        )
        checker.checkThrows(.invalidManifest, "authenticated manifest with entries out of canonical order is rejected") {
            _ = try decodeArchive(unsortedArchive, credential: .syncedRecoveryKey(rawRecoveryKey))
        }

        // 8. Duplicate entry names / IDs on encode and through the parser.
        let duplicateID = UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!
        let duplicateEntry = ArchiveEntry(kind: .note, id: duplicateID, payload: Data("duplicate".utf8))
        checker.checkThrows(.duplicateEntryName, "encoder rejects duplicate entry names") {
            _ = try encodeToData(
                ArchiveContents(entries: [duplicateEntry, duplicateEntry]),
                recoveryKey: rawRecoveryKey,
                material: testMaterial(seed: 0x31)
            )
        }

        let sharedID = UUID(uuidString: "00000000-0000-0000-0000-0000000000D2")!
        let sharedNote = ArchiveEntry(kind: .note, id: sharedID, payload: Data("note".utf8))
        let sharedTask = ArchiveEntry(kind: .task, id: sharedID, payload: Data("task".utf8))
        checker.checkThrows(.duplicateEntryID, "encoder rejects one record ID used by two kinds") {
            _ = try encodeToData(
                ArchiveContents(entries: [sharedNote, sharedTask]),
                recoveryKey: rawRecoveryKey,
                material: testMaterial(seed: 0x32)
            )
        }

        let duplicateName = ArchiveEntryID(
            kind: .note,
            recordID: UUID(uuidString: "00000000-0000-0000-0000-0000000000D3")!
        ).canonicalName
        let duplicateManifestArchive = try encodeRawToData(
            [
                (name: duplicateName, payload: Data("one".utf8)),
                (name: duplicateName, payload: Data("two".utf8))
            ],
            recoveryKey: rawRecoveryKey,
            material: testMaterial(seed: 0x33)
        )
        checker.checkThrows(.duplicateEntryName, "parser rejects duplicate entry names in an authenticated manifest") {
            _ = try decodeArchive(duplicateManifestArchive, credential: .syncedRecoveryKey(rawRecoveryKey))
        }

        let crossKindID = UUID(uuidString: "00000000-0000-0000-0000-0000000000D4")!
        let crossNoteName = ArchiveEntryID(kind: .note, recordID: crossKindID).canonicalName
        let crossTaskName = ArchiveEntryID(kind: .task, recordID: crossKindID).canonicalName
        let crossKindArchive = try encodeRawToData(
            [
                (name: crossNoteName, payload: Data("note".utf8)),
                (name: crossTaskName, payload: Data("task".utf8))
            ],
            recoveryKey: rawRecoveryKey,
            material: testMaterial(seed: 0x34)
        )
        checker.checkThrows(.duplicateEntryID, "parser rejects a duplicate record ID across different kinds") {
            _ = try decodeArchive(crossKindArchive, credential: .syncedRecoveryKey(rawRecoveryKey))
        }

        // 9. Path-like, traversal and noncanonical IDs in authenticated manifests.
        let pathID = UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!
        let pathLower = pathID.uuidString.lowercased()
        let pathUpper = pathID.uuidString.uppercased()
        let pathLikeNames = [
            "notes/../../etc/passwd",
            "notes/\(pathLower)/extra",
            "../notes/\(pathLower)",
            "notes/\(pathUpper)",
            "notes\\\(pathLower)",
            "notes/\(pathLower)\u{0}",
            "notes/%2e%2e"
        ]
        for (index, badName) in pathLikeNames.enumerated() {
            let archive = try encodeRawToData(
                [(name: badName, payload: Data("path-\(index)".utf8))],
                recoveryKey: rawRecoveryKey,
                material: testMaterial(seed: UInt8(0x60 + index))
            )
            checker.checkThrows(.invalidEntryName, "path-like or noncanonical entry name #\(index + 1) is rejected") {
                _ = try decodeArchive(archive, credential: .syncedRecoveryKey(rawRecoveryKey))
            }
        }

        // 10. No partial activation: a failed decode never replaces the
        //     caller's active contents value.
        let activeEntry = ArchiveEntry(
            kind: .note,
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!,
            payload: Data("active-library".utf8)
        )
        let baseline = ArchiveContents(entries: [activeEntry])
        var active = baseline
        let tamperedForActivation = flippingByte(golden, at: entryFrameStart + 4 + 2)
        do {
            active = try decodeArchive(
                tamperedForActivation,
                credential: .syncedRecoveryKey(goldenRecoveryKey)
            )
            checker.check(false, "no partial activation: tampered archive must not decode")
        } catch {
            checker.check(active == baseline, "no partial activation: failed decode leaves prior contents untouched")
        }

        // 11. Synthetic meetings / notes / tasks / facts / chats round-trip
        //     through all three recovery factors.
        try checkSyntheticRoundTrip(checker)

        // 12. Multi-chunk entry, portable chunkSize header and empty payload.
        let audioID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
        let largePayload = Data(repeating: 0x5A, count: 1_048_576 + 37)
        let largeContents = ArchiveContents(entries: [
            ArchiveEntry(kind: .audio, id: audioID, payload: largePayload)
        ])
        let largeArchive = try encodeToData(
            largeContents,
            recoveryKey: rawRecoveryKey,
            material: testMaterial(seed: 0x88)
        )
        let decodedLarge = try decodeArchive(largeArchive, credential: .syncedRecoveryKey(rawRecoveryKey))
        checker.check(decodedLarge == largeContents, "multi-chunk entry spanning two frames round-trips exactly")

        let customChunkPayload = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let customChunkID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F3")!
        let customChunkContents = ArchiveContents(entries: [
            ArchiveEntry(kind: .audio, id: customChunkID, payload: customChunkPayload)
        ])
        let customChunkArchive = try encodeToData(
            customChunkContents,
            recoveryKey: rawRecoveryKey,
            limits: ArchiveLimits(chunkSize: 65_536),
            material: testMaterial(seed: 0x8A)
        )
        let decodedCustomChunk = try decodeArchive(
            customChunkArchive,
            credential: .syncedRecoveryKey(rawRecoveryKey)
        )
        checker.check(
            decodedCustomChunk == customChunkContents,
            "archive header chunk size is used on decode (64 KiB fixture decodes with default limits)"
        )

        let emptyEntryID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F2")!
        let emptyEntryContents = ArchiveContents(entries: [
            ArchiveEntry(kind: .note, id: emptyEntryID, payload: Data())
        ])
        let emptyEntryArchive = try encodeToData(
            emptyEntryContents,
            recoveryKey: rawRecoveryKey,
            material: testMaterial(seed: 0x89)
        )
        let decodedEmptyEntry = try decodeArchive(
            emptyEntryArchive,
            credential: .syncedRecoveryKey(rawRecoveryKey)
        )
        checker.check(decodedEmptyEntry == emptyEntryContents, "zero-byte entry (zero frames) round-trips with digest check")
    }

    private static func checkSyntheticRoundTrip(_ checker: Checker) throws {
        let meetingID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let noteID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let taskID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let factID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let chatID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let turnID = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
        let baseTime = Date(timeIntervalSince1970: 1_800_000_000)

        let meeting = SyntheticMeeting(
            id: meetingID,
            title: "Product X sync",
            createdAt: baseTime,
            transcript: "[0s] Keep the API, 但是移除 export button。五台，不是五十台。",
            linkedNoteIDs: [noteID],
            linkedTaskIDs: [taskID]
        )
        let note = SyntheticNote(
            id: noteID,
            title: "Decision notes",
            body: "Keep the API. Ship five units, not fifty. Remove the export button.",
            modifiedAt: baseTime.addingTimeInterval(60),
            linkedMeetingID: meetingID
        )
        let task = SyntheticTask(
            id: taskID,
            text: "Remove the export button",
            owner: "Me",
            due: "Friday",
            completed: false,
            sourceMeetingID: meetingID,
            sourceSegmentID: "zh-CN:1"
        )
        let fact = SyntheticFact(
            id: factID,
            text: "Founder prefers keeping the API",
            category: "manual",
            state: "confirmed",
            sourceMeetingID: meetingID,
            sourceSegmentID: "en-US:0",
            evidence: "Keep the API"
        )
        let citation = SyntheticCitation(
            sourceID: meetingID,
            segmentID: "zh-CN:1",
            quotedText: "但是移除 export button"
        )
        let turn = SyntheticTurn(
            id: turnID,
            question: "What did we decide about Product X?",
            answer: "Ship five units and remove the export button.",
            citations: [citation],
            stale: false
        )
        let chat = SyntheticChat(id: chatID, scope: "meeting", turns: [turn])

        // Deliberately unsorted input order; encoding/decoding must canonicalize.
        let entries = [
            ArchiveEntry(kind: .chat, id: chat.id, payload: try canonicalJSON(chat)),
            ArchiveEntry(kind: .fact, id: fact.id, payload: try canonicalJSON(fact)),
            ArchiveEntry(kind: .task, id: task.id, payload: try canonicalJSON(task)),
            ArchiveEntry(kind: .note, id: note.id, payload: try canonicalJSON(note)),
            ArchiveEntry(kind: .meeting, id: meeting.id, payload: try canonicalJSON(meeting))
        ]

        let passkeyKey = ArchivePasskeyPRFKey(
            credentialID: rangeBytes(0xA1, 16),
            prfOutput: rangeBytes(0xB1, 32)
        )
        // Stand-in for the synchronizable iCloud Keychain recovery secret;
        // random here exercises the production random-key path.
        let recoveryKey = ArchiveSyncedRecoveryKey.random()
        let passphrase = "synthetic-fixture-passphrase"

        let archive = try encodeToData(
            ArchiveContents(entries: entries),
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphrase,
            material: nil
        )

        // Same opaque bytes can be stored in iCloud Drive / a CloudKit asset
        // and read on a second device signed into the same Apple ID.
        let decodedWithPasskey = try decodeArchive(archive, credential: .passkeyPRF(passkeyKey))
        let decodedWithRecovery = try decodeArchive(archive, credential: .syncedRecoveryKey(recoveryKey))
        let decodedWithPassphrase = try decodeArchive(archive, credential: .passphrase(passphrase))
        checker.check(
            decodedWithPasskey == decodedWithRecovery && decodedWithRecovery == decodedWithPassphrase,
            "all three recovery factors unwrap the same synthetic snapshot"
        )
        let decoded = decodedWithRecovery

        checker.check(
            archive.range(of: Data(passphrase.utf8)) == nil,
            "archive bytes never contain the passphrase"
        )
        checker.check(
            archive.range(of: recoveryKey.secret) == nil,
            "archive bytes never contain the synced recovery secret"
        )
        checker.check(
            archive.range(of: passkeyKey.prfOutput) == nil,
            "archive bytes never contain the passkey PRF output"
        )

        checker.check(decoded.entries.count == 5, "synthetic round-trip keeps all five record families")
        let expectedNames = [
            ArchiveEntryID(kind: .chat, recordID: chatID).canonicalName,
            ArchiveEntryID(kind: .fact, recordID: factID).canonicalName,
            ArchiveEntryID(kind: .meeting, recordID: meetingID).canonicalName,
            ArchiveEntryID(kind: .note, recordID: noteID).canonicalName,
            ArchiveEntryID(kind: .task, recordID: taskID).canonicalName
        ]
        checker.check(
            decoded.entries.map(\.canonicalName) == expectedNames,
            "synthetic round-trip uses canonical ID-based names in sorted order"
        )

        let payloads = Dictionary(uniqueKeysWithValues: decoded.entries.map { ($0.canonicalName, $0.payload) })
        guard let meetingPayload = payloads[ArchiveEntryID(kind: .meeting, recordID: meetingID).canonicalName],
              let notePayload = payloads[ArchiveEntryID(kind: .note, recordID: noteID).canonicalName],
              let taskPayload = payloads[ArchiveEntryID(kind: .task, recordID: taskID).canonicalName],
              let factPayload = payloads[ArchiveEntryID(kind: .fact, recordID: factID).canonicalName],
              let chatPayload = payloads[ArchiveEntryID(kind: .chat, recordID: chatID).canonicalName] else {
            checker.check(false, "synthetic round-trip contains every expected kind and ID entry")
            return
        }
        checker.check(true, "synthetic round-trip contains every expected kind and ID entry")

        let decodedMeeting = try JSONDecoder().decode(SyntheticMeeting.self, from: meetingPayload)
        let decodedNote = try JSONDecoder().decode(SyntheticNote.self, from: notePayload)
        let decodedTask = try JSONDecoder().decode(SyntheticTask.self, from: taskPayload)
        let decodedFact = try JSONDecoder().decode(SyntheticFact.self, from: factPayload)
        let decodedChat = try JSONDecoder().decode(SyntheticChat.self, from: chatPayload)

        checker.check(decodedMeeting == meeting, "meeting payload survives the protected round-trip")
        checker.check(decodedNote == note, "note payload survives the protected round-trip")
        checker.check(decodedTask == task, "task payload survives the protected round-trip")
        checker.check(decodedFact == fact, "fact payload survives the protected round-trip")
        checker.check(decodedChat == chat, "chat payload survives the protected round-trip")

        checker.check(decodedMeeting.linkedNoteIDs == [decodedNote.id], "meeting-to-note link survives")
        checker.check(decodedMeeting.linkedTaskIDs == [decodedTask.id], "meeting-to-task link survives")
        checker.check(decodedNote.linkedMeetingID == decodedMeeting.id, "note-to-meeting link survives")
        checker.check(
            decodedTask.sourceMeetingID == decodedMeeting.id && decodedTask.sourceSegmentID == "zh-CN:1",
            "task provenance link survives"
        )
        checker.check(
            decodedFact.sourceMeetingID == decodedMeeting.id
                && decodedFact.sourceSegmentID == "en-US:0"
                && decodedFact.evidence == "Keep the API",
            "fact provenance link survives"
        )
        checker.check(
            decodedChat.turns.first?.citations.first?.sourceID == decodedMeeting.id
                && decodedChat.turns.first?.citations.first?.segmentID == "zh-CN:1",
            "chat citation link survives"
        )

        let fixedMaterial = testMaterial(seed: 0x77)
        let sortedOriginal = ArchiveContents(entries: entries.sorted { $0.canonicalName < $1.canonicalName })
        let reencodedOriginal = try encodeToData(
            sortedOriginal,
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphrase,
            material: fixedMaterial
        )
        let reencodedDecoded = try encodeToData(
            decoded,
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphrase,
            material: fixedMaterial
        )
        checker.check(
            reencodedOriginal == reencodedDecoded,
            "decoded snapshot re-encodes to the same canonical archive bytes"
        )

        checker.checkThrows(.tooManyEntries, "decoder rejects the five-entry fixture over a four-entry limit") {
            _ = try decodeArchive(
                archive,
                credential: .syncedRecoveryKey(recoveryKey),
                limits: ArchiveLimits(maximumEntryCount: 4)
            )
        }

        // 13. Optional recovery-factor combinations.
        let singleContents = ArchiveContents(entries: [goldenEntry])

        let recoveryOnlyArchive = try encodeToData(
            singleContents,
            recoveryKey: recoveryKey,
            material: testMaterial(seed: 0x90)
        )
        let decodedRecoveryOnly = try decodeArchive(
            recoveryOnlyArchive,
            credential: .syncedRecoveryKey(recoveryKey)
        )
        checker.check(
            decodedRecoveryOnly == singleContents,
            "iCloud-only archive restores with the synced recovery key (second-phone path)"
        )
        checker.checkThrows(.noMatchingKeySlot, "iCloud-only archive rejects a passphrase credential") {
            _ = try decodeArchive(recoveryOnlyArchive, credential: .passphrase("unused-passphrase"))
        }
        checker.checkThrows(.noMatchingKeySlot, "iCloud-only archive rejects an unregistered passkey") {
            _ = try decodeArchive(recoveryOnlyArchive, credential: .passkeyPRF(passkeyKey))
        }
        checker.checkThrows(.noMatchingKeySlot, "iCloud-only archive rejects a mismatched recovery reference") {
            _ = try decodeArchive(
                recoveryOnlyArchive,
                credential: .syncedRecoveryKey(ArchiveSyncedRecoveryKey(
                    reference: rangeBytes(0xD1, 16),
                    secret: recoveryKey.secret
                ))
            )
        }

        let passkeyOnlyArchive = try encodeToData(
            singleContents,
            passkeyKey: passkeyKey,
            material: testMaterial(seed: 0x91)
        )
        let decodedPasskeyOnly = try decodeArchive(
            passkeyOnlyArchive,
            credential: .passkeyPRF(passkeyKey)
        )
        checker.check(
            decodedPasskeyOnly == singleContents,
            "passkey-only archive restores with the PRF-wrapped data key"
        )
        checker.checkThrows(.noMatchingKeySlot, "passkey-only archive rejects a synced recovery key") {
            _ = try decodeArchive(passkeyOnlyArchive, credential: .syncedRecoveryKey(recoveryKey))
        }
        checker.checkThrows(.authenticationFailed, "passkey-only archive rejects a wrong PRF output") {
            _ = try decodeArchive(
                passkeyOnlyArchive,
                credential: .passkeyPRF(ArchivePasskeyPRFKey(
                    credentialID: passkeyKey.credentialID,
                    prfOutput: rangeBytes(0xB2, 32)
                ))
            )
        }

        let passphraseOnlyPassphrase = "passphrase-only-fixture"
        let passphraseOnlyArchive = try encodeToData(
            singleContents,
            passphraseFallback: passphraseOnlyPassphrase,
            material: testMaterial(seed: 0x92)
        )
        let decodedPassphraseOnly = try decodeArchive(
            passphraseOnlyArchive,
            credential: .passphrase(passphraseOnlyPassphrase)
        )
        checker.check(
            decodedPassphraseOnly == singleContents,
            "optional passphrase-only archive restores with its passphrase"
        )
        checker.checkThrows(.noMatchingKeySlot, "passphrase-only archive rejects a synced recovery key") {
            _ = try decodeArchive(passphraseOnlyArchive, credential: .syncedRecoveryKey(recoveryKey))
        }
        checker.checkThrows(.noMatchingKeySlot, "passphrase-only archive rejects an unregistered passkey") {
            _ = try decodeArchive(passphraseOnlyArchive, credential: .passkeyPRF(passkeyKey))
        }
    }

    // MARK: - Helpers

    struct HeaderLayout {
        let headerLength: Int
        let slotCount: Int
        let firstSlotOffset: Int
        let passphraseCredentialOffset: Int?
    }

    /// Parses only the public header shape for test offsets. The production
    /// parser lives in LibraryArchive and enforces every slot/name/limit rule.
    static func headerLayout(in data: Data) -> HeaderLayout {
        let bytes = [UInt8](data)
        precondition(bytes.count >= LibraryArchive.headerPrefixLength, "header prefix missing")
        let slotCount = Int(uint16BE(in: data, at: 34))
        var cursor = LibraryArchive.headerPrefixLength
        var passphraseCredentialOffset: Int?
        for _ in 0..<slotCount {
            precondition(cursor + 4 <= bytes.count, "slot header missing")
            let kind = bytes[cursor]
            let credentialLength = Int(uint16BE(in: data, at: cursor + 2))
            let credentialOffset = cursor + 4
            if kind == 3 { passphraseCredentialOffset = credentialOffset }
            cursor = credentialOffset + credentialLength + 12 + 48
        }
        let headerLength = cursor + 12
        precondition(headerLength <= bytes.count, "header body missing")
        return HeaderLayout(
            headerLength: headerLength,
            slotCount: slotCount,
            firstSlotOffset: LibraryArchive.headerPrefixLength,
            passphraseCredentialOffset: passphraseCredentialOffset
        )
    }

    static func encodeToData(
        _ contents: ArchiveContents,
        passkeyKey: ArchivePasskeyPRFKey? = nil,
        recoveryKey: ArchiveSyncedRecoveryKey? = nil,
        passphraseFallback: String? = nil,
        limits: ArchiveLimits = .default,
        material: ArchiveSealingMaterial? = nil
    ) throws -> Data {
        var sink = DataArchiveByteSink()
        try LibraryArchive.encode(
            contents,
            passkeyKey: passkeyKey,
            recoveryKey: recoveryKey,
            passphraseFallback: passphraseFallback,
            to: &sink,
            limits: limits,
            sealingMaterial: material
        )
        return sink.data
    }

    static func encodeRawToData(
        _ rawEntries: [(name: String, payload: Data)],
        recoveryKey: ArchiveSyncedRecoveryKey,
        material: ArchiveSealingMaterial,
        limits: ArchiveLimits = .default
    ) throws -> Data {
        var sink = DataArchiveByteSink()
        try LibraryArchive.encodeUncheckedForTesting(
            rawEntries: rawEntries,
            recoveryKey: recoveryKey,
            to: &sink,
            limits: limits,
            sealingMaterial: material
        )
        return sink.data
    }

    static func decodeArchive(
        _ data: Data,
        credential: ArchiveUnlockCredential,
        limits: ArchiveLimits = .default
    ) throws -> ArchiveContents {
        var source = DataArchiveByteSource(data)
        return try LibraryArchive.decode(from: &source, credential: credential, limits: limits)
    }

    static func canonicalJSON<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func testMaterial(seed: UInt8) -> ArchiveSealingMaterial {
        let value = Int(seed)
        return ArchiveSealingMaterial(
            archiveID: Data((0..<16).map { UInt8((value * 7 + $0) & 0xff) }),
            dataKey: Data((0..<32).map { UInt8((value * 11 + $0 + 3) & 0xff) }),
            nonceBase: Data((0..<12).map { UInt8((value * 13 + $0 + 5) & 0xff) }),
            passphraseSalt: Data((0..<32).map { UInt8((value * 17 + $0 + 7) & 0xff) }),
            passkeyWrapNonce: Data((0..<12).map { UInt8((value * 19 + $0 + 9) & 0xff) }),
            iCloudWrapNonce: Data((0..<12).map { UInt8((value * 23 + $0 + 11) & 0xff) }),
            passphraseWrapNonce: Data((0..<12).map { UInt8((value * 29 + $0 + 13) & 0xff) })
        )
    }

    static func hexData(_ hex: String) -> Data {
        let digits: [UInt8] = hex.utf8.filter { byte in
            (byte >= 48 && byte <= 57)
                || (byte >= 65 && byte <= 70)
                || (byte >= 97 && byte <= 102)
        }
        precondition(digits.count % 2 == 0, "hex literal must contain an even number of digits")

        func nibble(_ byte: UInt8) -> UInt8 {
            if byte >= 48 && byte <= 57 { return byte - 48 }
            if byte >= 65 && byte <= 70 { return byte - 65 + 10 }
            return byte - 97 + 10
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            bytes.append((nibble(digits[index]) << 4) | nibble(digits[index + 1]))
            index += 2
        }
        return Data(bytes)
    }

    static func flippingByte(_ data: Data, at index: Int) -> Data {
        var bytes = [UInt8](data)
        precondition(bytes.indices.contains(index), "bit-flip index out of range")
        bytes[index] ^= 0x01
        return Data(bytes)
    }

    static func settingBytes(_ data: Data, at offset: Int, _ replacement: [UInt8]) -> Data {
        var bytes = [UInt8](data)
        precondition(offset >= 0 && offset + replacement.count <= bytes.count, "replacement out of range")
        bytes.replaceSubrange(offset..<(offset + replacement.count), with: replacement)
        return Data(bytes)
    }

    static func appendingByte(_ data: Data, _ byte: UInt8) -> Data {
        var copy = data
        copy.append(byte)
        return copy
    }

    static func uint16BE(in data: Data, at offset: Int) -> UInt16 {
        let bytes = [UInt8](data)
        precondition(offset >= 0 && offset + 2 <= bytes.count, "uint16 read out of range")
        return (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    static func uint32BE(in data: Data, at offset: Int) -> Int {
        let bytes = [UInt8](data)
        precondition(offset >= 0 && offset + 4 <= bytes.count, "uint32 read out of range")
        return (Int(bytes[offset]) << 24)
            | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8)
            | Int(bytes[offset + 3])
    }
}

// MARK: - Check bookkeeping

private final class Checker {
    private(set) var count = 0
    private(set) var failures: [String] = []

    func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        count += 1
        if !condition() {
            failures.append(label)
        }
    }

    func checkThrows(_ expected: LibraryArchiveError, _ label: String, _ body: () throws -> Void) {
        count += 1
        do {
            try body()
            failures.append("\(label): expected \(expected), got success")
        } catch let error as LibraryArchiveError {
            if error != expected {
                failures.append("\(label): expected \(expected), got \(error)")
            }
        } catch {
            failures.append("\(label): expected \(expected), got unexpected error \(error)")
        }
    }
}

private struct CheckFailure: Error, CustomStringConvertible {
    let failed: Int
    let total: Int

    var description: String {
        "Library archive checks failed: \(failed) of \(total)"
    }
}

// MARK: - Synthetic payload shapes

private struct SyntheticMeeting: Codable, Equatable {
    let id: UUID
    let title: String
    let createdAt: Date
    let transcript: String
    let linkedNoteIDs: [UUID]
    let linkedTaskIDs: [UUID]
}

private struct SyntheticNote: Codable, Equatable {
    let id: UUID
    let title: String
    let body: String
    let modifiedAt: Date
    let linkedMeetingID: UUID
}

private struct SyntheticTask: Codable, Equatable {
    let id: UUID
    let text: String
    let owner: String
    let due: String
    let completed: Bool
    let sourceMeetingID: UUID
    let sourceSegmentID: String
}

private struct SyntheticFact: Codable, Equatable {
    let id: UUID
    let text: String
    let category: String
    let state: String
    let sourceMeetingID: UUID
    let sourceSegmentID: String
    let evidence: String
}

private struct SyntheticChat: Codable, Equatable {
    let id: UUID
    let scope: String
    let turns: [SyntheticTurn]
}

private struct SyntheticTurn: Codable, Equatable {
    let id: UUID
    let question: String
    let answer: String
    let citations: [SyntheticCitation]
    let stale: Bool
}

private struct SyntheticCitation: Codable, Equatable {
    let sourceID: UUID
    let segmentID: String
    let quotedText: String
}

// MARK: - Byte-literal helpers for fixed test vectors

private func rangeBytes(_ start: Int, _ count: Int) -> Data {
    Data((0..<count).map { UInt8((start + $0) & 0xff) })
}
