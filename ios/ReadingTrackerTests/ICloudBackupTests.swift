import XCTest
@testable import ReadingTracker

final class ICloudBackupTests: XCTestCase {
    private func manifest(id: String, createdAt: TimeInterval) -> ICloudBackupManifest {
        ICloudBackupManifest(
            formatVersion: 1,
            backupID: id,
            createdAt: Date(timeIntervalSince1970: createdAt),
            deviceName: "Test iPhone",
            appVersion: "0.1.0",
            schemaMigrationCount: 37,
            lastMigrationName: "v37-voice-read",
            previousBackupID: nil,
            bookCount: 3,
            totalBytes: 1234,
            databaseFileName: "\(id).sqlite",
            databaseSHA256: "abc",
            databaseSize: 100,
            files: [.init(name: "book.epub", sha256: "def", size: 1134)],
            preferencesBase64: "",
            missingFileNames: ["gone.epub"])
    }

    func testManifestEncodeDecodeRoundTrip() throws {
        let original = manifest(id: "ID-1", createdAt: 1_700_000_000)
        let data = try ICloudBackupLogic.encodeManifest(original)
        let decoded = try ICloudBackupLogic.decodeManifest(data)
        XCTAssertEqual(decoded, original)
    }

    func testRetentionKeepsNewestThree() {
        let manifests = (1...5).map { manifest(id: "ID-\($0)", createdAt: TimeInterval($0 * 100)) }
        let (kept, remove) = ICloudBackupLogic.retention(manifests: manifests.shuffled())
        XCTAssertEqual(kept.map(\.backupID), ["ID-5", "ID-4", "ID-3"])
        XCTAssertEqual(remove.map(\.backupID), ["ID-2", "ID-1"])
    }

    func testRetentionWithFewerThanLimitRemovesNothing() {
        let manifests = [manifest(id: "ID-1", createdAt: 100)]
        let (kept, remove) = ICloudBackupLogic.retention(manifests: manifests)
        XCTAssertEqual(kept.map(\.backupID), ["ID-1"])
        XCTAssertTrue(remove.isEmpty)
    }

    func testGarbageCollectionRespectsReferencesAndAge() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        let day: TimeInterval = 24 * 60 * 60
        let stored = [
            ICloudBackupLogic.StoredFileInfo(name: "referenced", modifiedAt: now.addingTimeInterval(-30 * day)),
            ICloudBackupLogic.StoredFileInfo(name: "old-orphan", modifiedAt: now.addingTimeInterval(-8 * day)),
            ICloudBackupLogic.StoredFileInfo(name: "young-orphan", modifiedAt: now.addingTimeInterval(-1 * day)),
        ]
        let candidates = ICloudBackupLogic.garbageCollectionCandidates(
            stored: stored, referenced: ["referenced"], now: now)
        XCTAssertEqual(candidates, ["old-orphan"])
    }

    func testPreferenceAllowlistFiltering() {
        let dictionary: [String: Any] = [
            "readerSettings": "kept",
            "someOneTimeFlag": true,
            "icloudBackup.lastBackupID": "never",
        ]
        let filtered = ICloudBackupLogic.filteredPreferences(
            dictionary, allowlist: ["readerSettings"], prefixes: [])
        XCTAssertEqual(Array(filtered.keys), ["readerSettings"])
    }

    func testPreferenceEncodeDecodeDropsNonAllowlistedKeys() throws {
        // The real allowlist must never contain backup bookkeeping keys.
        XCTAssertFalse(ICloudBackupLogic.preferenceAllowlist.contains("icloudBackup.lastBackupID"))
        XCTAssertFalse(ICloudBackupLogic.preferenceAllowlist.contains("icloudBackup.fingerprint"))
        let encoded = try ICloudBackupLogic.encodePreferences([
            "icloudBackup.lastBackupID": "x",
            "notARealPreference": "y",
        ])
        let decoded = try ICloudBackupLogic.decodePreferences(base64: encoded)
        XCTAssertTrue(decoded.isEmpty)
    }

    func testStopwatchSessionKeysAreBackedUp() {
        XCTAssertTrue(ICloudBackupLogic.isBackedUpPreferenceKey("physical-reading-session-abc"))
        XCTAssertTrue(ICloudBackupLogic.isBackedUpPreferenceKey("reader-settings"))
        XCTAssertFalse(ICloudBackupLogic.isBackedUpPreferenceKey("voiceReadFluidAudioModelDownloaded"))
        XCTAssertFalse(ICloudBackupLogic.isBackedUpPreferenceKey("hardcover-genre-reclassification-v2"))
    }

    func testFingerprintChangesWithContent() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let database = [ICloudBackupLogic.FingerprintEntry(
            name: "library.sqlite", size: 100, modifiedAt: date)]
        let books = [ICloudBackupLogic.FingerprintEntry(
            name: "a.epub", size: 10, modifiedAt: date)]
        let first = ICloudBackupLogic.fingerprint(databaseEntries: database, bookEntries: books)
        // Same inputs, different order: same fingerprint.
        XCTAssertEqual(first, ICloudBackupLogic.fingerprint(
            databaseEntries: database, bookEntries: books))
        // A changed book file changes it.
        let changedBooks = [ICloudBackupLogic.FingerprintEntry(
            name: "a.epub", size: 11, modifiedAt: date)]
        XCTAssertNotEqual(first, ICloudBackupLogic.fingerprint(
            databaseEntries: database, bookEntries: changedBooks))
        // A changed database changes it.
        let changedDatabase = [ICloudBackupLogic.FingerprintEntry(
            name: "library.sqlite", size: 100, modifiedAt: date.addingTimeInterval(1))]
        XCTAssertNotEqual(first, ICloudBackupLogic.fingerprint(
            databaseEntries: changedDatabase, bookEntries: books))
    }

    func testPlaceholderNameMapping() {
        XCTAssertEqual(
            ICloudBackupLogic.realName(forPlaceholderName: ".20260101T000000Z-ID.json.icloud"),
            "20260101T000000Z-ID.json")
        XCTAssertNil(ICloudBackupLogic.realName(forPlaceholderName: "plain.json"))
        XCTAssertNil(ICloudBackupLogic.realName(forPlaceholderName: ".icloud"))
    }

    func testRelativeNameHandlesPrivatePrefixMismatch() {
        // Enumerator paths are symlink-resolved (/private/var) while the
        // storage directory is spelled /var; names must still come out flat.
        XCTAssertEqual(
            ICloudBackupLogic.relativeName(
                filePath: "/private/var/mobile/Containers/Data/Application/UUID/Library/Application Support/Books/ABC-cover.jpg",
                directoryPath: "/var/mobile/Containers/Data/Application/UUID/Library/Application Support/Books"),
            "ABC-cover.jpg")
        XCTAssertEqual(
            ICloudBackupLogic.relativeName(
                filePath: "/var/mobile/Books/ABC.epub",
                directoryPath: "/var/mobile/Books/"),
            "ABC.epub")
        XCTAssertEqual(
            ICloudBackupLogic.relativeName(
                filePath: "/somewhere/else/ABC.epub",
                directoryPath: "/var/mobile/Books"),
            "ABC.epub")
    }

    func testManifestFileName() {
        let name = ICloudBackupLogic.manifestFileName(
            createdAt: Date(timeIntervalSince1970: 0), backupID: "ID-1")
        XCTAssertEqual(name, "19700101T000000Z-ID-1.json")
    }
}
