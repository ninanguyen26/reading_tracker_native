import CryptoKit
import Foundation
import GRDB
import UIKit

// MARK: - Manifest

/// One iCloud backup snapshot. The manifest is written last and is the
/// commit point: a backup only exists once its manifest is in the container.
/// Book/cover files are stored once per content hash under Files/, so later
/// snapshots only upload what changed.
struct ICloudBackupManifest: Codable, Equatable, Identifiable {
    struct FileEntry: Codable, Equatable {
        /// Name inside the Books folder (relative path).
        var name: String
        var sha256: String
        var size: Int64
    }

    var formatVersion: Int
    var backupID: String
    var createdAt: Date
    var deviceName: String
    var appVersion: String
    var schemaMigrationCount: Int
    var lastMigrationName: String
    var previousBackupID: String?
    var bookCount: Int
    /// Database snapshot + unique book/cover bytes.
    var totalBytes: Int64
    var databaseFileName: String
    var databaseSHA256: String
    var databaseSize: Int64
    var files: [FileEntry]
    /// Base64 property-list data of the allowlisted preference keys.
    var preferencesBase64: String
    /// Files the database references but that were missing on the device
    /// that made the backup. The backup still succeeds without them.
    var missingFileNames: [String]

    var id: String { backupID }
}

// MARK: - Pure logic (unit tested)

enum ICloudBackupLogic {
    static let containerIdentifier = "iCloud.com.apphibian-llc.readingtracker"
    static let retainedManifestCount = 3
    static let garbageCollectionMinAge: TimeInterval = 7 * 24 * 60 * 60

    /// UserDefaults keys that travel with the backup. Everything else in
    /// UserDefaults (one-time flags, caches, backup bookkeeping itself,
    /// the voice-model downloaded flag) stays on the device.
    static let preferenceAllowlist: Set<String> = [
        "reader-settings",            // ReaderSettingsStore: font, theme, layout
        "epub-reader-footer",         // ReaderSettings.FooterDisplay
        "reader-show-clock",
        "epub-reading-speed",
        "highlight-palette",          // HighlightPaletteStore
        "library-layout",             // grid/list
        "library-sort",
        "library-shelf",              // selected shelf (shelf IDs live in the database)
        "voice-read-default-voice",
        "voice-read-speed",
        "home-discover-feedback",     // recommendation feedback
        "home-discover-feedback-books",
    ]

    /// In-progress stopwatch sessions are stored per book under
    /// "physical-reading-session-<bookID>"; they travel too, so switching
    /// devices mid-session keeps the elapsed time. Logged sessions are in
    /// the database.
    static let preferenceKeyPrefixes: [String] = [
        "physical-reading-session-",
    ]

    static func isBackedUpPreferenceKey(_ key: String) -> Bool {
        preferenceAllowlist.contains(key)
            || preferenceKeyPrefixes.contains { key.hasPrefix($0) }
    }

    struct StoredFileInfo: Equatable {
        var name: String
        var modifiedAt: Date
    }

    struct FingerprintEntry: Equatable {
        var name: String
        var size: Int64
        var modifiedAt: Date
    }

    /// Newest first; ties broken by backupID so the order is stable.
    static func sortedNewestFirst(_ manifests: [ICloudBackupManifest]) -> [ICloudBackupManifest] {
        manifests.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.backupID > $1.backupID
        }
    }

    static func retention(manifests: [ICloudBackupManifest],
                          keep: Int = retainedManifestCount)
        -> (kept: [ICloudBackupManifest], remove: [ICloudBackupManifest]) {
        let sorted = sortedNewestFirst(manifests)
        return (Array(sorted.prefix(keep)), Array(sorted.dropFirst(keep)))
    }

    /// Content-addressed files no retained manifest references, old enough
    /// that another device cannot still be mid-backup using them.
    static func garbageCollectionCandidates(stored: [StoredFileInfo],
                                            referenced: Set<String>,
                                            now: Date,
                                            minAge: TimeInterval = garbageCollectionMinAge) -> [String] {
        stored
            .filter { !referenced.contains($0.name) }
            .filter { now.timeIntervalSince($0.modifiedAt) > minAge }
            .map(\.name)
            .sorted()
    }

    static func filteredPreferences(_ dictionary: [String: Any],
                                    allowlist: Set<String> = preferenceAllowlist,
                                    prefixes: [String] = preferenceKeyPrefixes) -> [String: Any] {
        dictionary.filter { entry in
            allowlist.contains(entry.key)
                || prefixes.contains { entry.key.hasPrefix($0) }
        }
    }

    /// Change fingerprint for auto-backup: database file (plus its WAL if
    /// present) and the Books listing, by name, size and modification time.
    static func fingerprint(databaseEntries: [FingerprintEntry],
                            bookEntries: [FingerprintEntry]) -> String {
        func line(_ entry: FingerprintEntry) -> String {
            let micros = Int64(entry.modifiedAt.timeIntervalSince1970 * 1_000_000)
            return "\(entry.name)|\(entry.size)|\(micros)"
        }
        let canonical = (databaseEntries.sorted { $0.name < $1.name }.map(line)
            + ["--"]
            + bookEntries.sorted { $0.name < $1.name }.map(line))
            .joined(separator: "\n")
        return sha256Hex(Data(canonical.utf8))
    }

    /// iCloud placeholder files are named ".<real name>.icloud".
    static func realName(forPlaceholderName name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return nil }
        let real = String(name.dropFirst().dropLast(".icloud".count))
        return real.isEmpty ? nil : real
    }

    /// Name of a file relative to its directory. The file enumerator
    /// returns symlink-resolved paths (/private/var/...) while the
    /// storage directory is spelled /var/..., so compare both sides
    /// with the /private prefix stripped; never chop by character
    /// count, which mangles every name when the prefixes differ.
    static func relativeName(filePath: String, directoryPath: String) -> String {
        func normalized(_ path: String) -> String {
            var result = path
            if result.hasPrefix("/private/") {
                result = String(result.dropFirst("/private".count))
            }
            while result.count > 1 && result.hasSuffix("/") {
                result = String(result.dropLast())
            }
            return result
        }
        let file = normalized(filePath)
        let directory = normalized(directoryPath)
        if file.hasPrefix(directory + "/") {
            return String(file.dropFirst(directory.count + 1))
        }
        return (file as NSString).lastPathComponent
    }

    static func manifestFileName(createdAt: Date, backupID: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return "\(formatter.string(from: createdAt))-\(backupID).json"
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func encodeManifest(_ manifest: ICloudBackupManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(manifest)
    }

    static func decodeManifest(_ data: Data) throws -> ICloudBackupManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ICloudBackupManifest.self, from: data)
    }

    static func encodePreferences(_ dictionary: [String: Any]) throws -> String {
        let data = try PropertyListSerialization.data(
            fromPropertyList: filteredPreferences(dictionary), format: .binary, options: 0)
        return data.base64EncodedString()
    }

    static func decodePreferences(base64: String) throws -> [String: Any] {
        guard let data = Data(base64Encoded: base64) else {
            throw ICloudBackupError.corruptBackup("Saved settings in the backup could not be read.")
        }
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dictionary = object as? [String: Any] else {
            throw ICloudBackupError.corruptBackup("Saved settings in the backup could not be read.")
        }
        return filteredPreferences(dictionary)
    }
}

enum ICloudBackupError: LocalizedError {
    case signedOut
    case containerUnavailable
    case newerBackupExists(deviceName: String)
    case voiceSessionActive
    case backupFromNewerApp
    case corruptBackup(String)
    case downloadTimedOut(String)
    case noBackupFound

    var errorDescription: String? {
        switch self {
        case .signedOut:
            return "Sign in to iCloud on this device to use iCloud Backup."
        case .containerUnavailable:
            return "iCloud is signed in, but the app's iCloud container is not available yet. "
                + "Check that iCloud Drive is on, then try again."
        case .newerBackupExists(let deviceName):
            return "A newer backup from \(deviceName) exists. Restore it, or back up anyway to replace it."
        case .voiceSessionActive:
            return "Stop voice reading before restoring a backup."
        case .backupFromNewerApp:
            return "This backup was made by a newer version of Reading Tracker. Update the app, then restore."
        case .corruptBackup(let message):
            return message
        case .downloadTimedOut(let name):
            return "Downloading \(name) from iCloud took too long. Check your connection and try again."
        case .noBackupFound:
            return "No iCloud backup was found."
        }
    }
}

// MARK: - Manager

/// Owns iCloud backup state for the UI and runs backup/restore work off the
/// main actor. Snapshot backup, not live sync: the whole library (database,
/// book/cover files, allowlisted settings) is copied to the app's private
/// iCloud container, and restore replaces this device's library with a
/// snapshot. Restoring never swaps the live database object; it replaces the
/// contents in place so existing GRDB observations refresh the UI.
@MainActor
final class ICloudBackupManager: ObservableObject {
    enum Availability: Equatable {
        case unknown
        case signedOut
        /// Signed in, but the container URL is nil: provisioning/container
        /// setup problem, distinct from signed-out.
        case containerUnavailable
        case available
    }

    @Published private(set) var availability: Availability = .unknown
    /// Retained backups in iCloud, newest first.
    @Published private(set) var manifests: [ICloudBackupManifest] = []
    @Published private(set) var isWorking = false
    @Published private(set) var workingLabel = ""
    /// 0...1 while copying/downloading, nil when indeterminate.
    @Published private(set) var progress: Double?
    @Published private(set) var errorMessage: String?
    @Published private(set) var safetyCopyDate: Date?
    /// Set on a fresh install when a backup exists and has not been dismissed.
    @Published var freshInstallOffer: ICloudBackupManifest?
    @Published private(set) var autoBackupEnabled: Bool

    private let database: AppDatabase
    private let storage: BookStorage
    private let applicationSupport: URL
    private let isVoiceSessionActive: @MainActor () -> Bool
    private var hasCheckedOnLaunch = false

    private enum DefaultsKey {
        static let autoEnabled = "icloudBackup.autoEnabled"
        static let lastBackupID = "icloudBackup.lastBackupID"
        static let fingerprint = "icloudBackup.fingerprint"
        static let dismissedManifestID = "icloudBackup.dismissedManifestID"
    }

    init(database: AppDatabase, storage: BookStorage, applicationSupport: URL,
         isVoiceSessionActive: @escaping @MainActor () -> Bool = { false }) {
        self.database = database
        self.storage = storage
        self.applicationSupport = applicationSupport
        self.isVoiceSessionActive = isVoiceSessionActive
        // Auto-backup defaults on; only an explicit toggle turns it off.
        if UserDefaults.standard.object(forKey: DefaultsKey.autoEnabled) == nil {
            autoBackupEnabled = true
        } else {
            autoBackupEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.autoEnabled)
        }
        safetyCopyDate = ICloudBackupWorker.safetyCopyDate(applicationSupport: applicationSupport)
    }

    var newestManifest: ICloudBackupManifest? { manifests.first }

    /// The newest backup in iCloud was not made or restored by this device:
    /// another device backed up since. Auto-backup must not overwrite it.
    var hasNewerRemoteBackup: Bool {
        guard let newest = newestManifest else { return false }
        return newest.backupID != UserDefaults.standard.string(forKey: DefaultsKey.lastBackupID)
    }

    func setAutoBackupEnabled(_ enabled: Bool) {
        autoBackupEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.autoEnabled)
        if enabled {
            Task { await backupIfNeeded() }
        }
    }

    /// Launch: learn what is in iCloud, offer restore on a fresh install,
    /// otherwise auto-backup if the library changed since the last backup.
    func checkOnLaunch() async {
        guard !hasCheckedOnLaunch else { return }
        hasCheckedOnLaunch = true
        await refresh()
        guard availability == .available else { return }
        let bookCount = (try? await database.allBooks().count) ?? 0
        let baseline = UserDefaults.standard.string(forKey: DefaultsKey.lastBackupID)
        if bookCount == 0, baseline == nil, let newest = newestManifest,
           UserDefaults.standard.string(forKey: DefaultsKey.dismissedManifestID) != newest.backupID {
            freshInstallOffer = newest
            return
        }
        await backupIfNeeded()
    }

    /// Refresh availability and the list of backups in iCloud.
    func refresh() async {
        guard !isWorking else { return }
        isWorking = true
        workingLabel = "Checking iCloud…"
        progress = nil
        defer { isWorking = false; workingLabel = ""; progress = nil }
        do {
            let found = try await runWorker { worker in
                try worker.listManifests()
            }
            availability = .available
            manifests = found
            errorMessage = nil
        } catch ICloudBackupError.signedOut {
            availability = .signedOut
            manifests = []
            errorMessage = nil
        } catch ICloudBackupError.containerUnavailable {
            availability = .containerUnavailable
            manifests = []
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        safetyCopyDate = ICloudBackupWorker.safetyCopyDate(applicationSupport: applicationSupport)
    }

    /// Auto-backup entry point (launch, background, toggle turned on).
    /// Skips silently when signed out, unchanged, or when another device
    /// backed up since this device last did.
    func backupIfNeeded() async {
        guard autoBackupEnabled, !isWorking else { return }
        if availability != .available {
            await refresh()
        }
        guard availability == .available, !hasNewerRemoteBackup else { return }
        let baseline = UserDefaults.standard.string(forKey: DefaultsKey.lastBackupID)
        let storedFingerprint = UserDefaults.standard.string(forKey: DefaultsKey.fingerprint)
        let currentFingerprint = await runWorkerOptional { worker in
            worker.currentFingerprint()
        }
        guard let currentFingerprint, currentFingerprint != storedFingerprint else { return }
        // Never auto-backup an empty fresh install over nothing; a baseline
        // means this device had a library, so an emptied library still backs up.
        if baseline == nil {
            let bookCount = (try? await database.allBooks().count) ?? 0
            guard bookCount > 0 else { return }
        }
        await performBackup(force: false, isAutomatic: true)
    }

    /// Scene-phase background hook. The manifest-last design makes a backup
    /// that gets killed mid-copy harmless: no manifest, no backup.
    func backupInBackgroundIfNeeded() {
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "iCloudBackup") {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        Task {
            await backupIfNeeded()
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
            }
        }
    }

    /// Manual Back Up Now. `force` is required when a backup from another
    /// device is in iCloud; the UI confirms before passing true.
    func backUpNow(force: Bool) async {
        guard !isWorking else { return }
        if availability != .available {
            await refresh()
        }
        guard availability == .available else {
            errorMessage = availability == .signedOut
                ? ICloudBackupError.signedOut.errorDescription
                : ICloudBackupError.containerUnavailable.errorDescription
            return
        }
        if hasNewerRemoteBackup, !force, let newest = newestManifest {
            errorMessage = ICloudBackupError.newerBackupExists(deviceName: newest.deviceName).errorDescription
            return
        }
        await performBackup(force: force, isAutomatic: false)
    }

    func restore(_ manifest: ICloudBackupManifest) async {
        guard !isWorking else { return }
        guard !isVoiceSessionActive() else {
            errorMessage = ICloudBackupError.voiceSessionActive.errorDescription
            return
        }
        freshInstallOffer = nil
        isWorking = true
        workingLabel = "Restoring from iCloud…"
        progress = nil
        errorMessage = nil
        defer { isWorking = false; workingLabel = ""; progress = nil }
        do {
            let safetyDate = try await runWorker { worker in
                try worker.restore(manifest)
            }
            safetyCopyDate = safetyDate
            UserDefaults.standard.set(manifest.backupID, forKey: DefaultsKey.lastBackupID)
            UserDefaults.standard.removeObject(forKey: DefaultsKey.dismissedManifestID)
            await storeCurrentFingerprint()
            await refreshManifestsAfterWork()
        } catch {
            errorMessage = error.localizedDescription
            safetyCopyDate = ICloudBackupWorker.safetyCopyDate(applicationSupport: applicationSupport)
        }
    }

    /// Put back the library as it was before the last restore. The current
    /// library becomes the new safety copy, so reverting is itself undoable.
    func revertToSafetyCopy() async {
        guard !isWorking else { return }
        guard !isVoiceSessionActive() else {
            errorMessage = ICloudBackupError.voiceSessionActive.errorDescription
            return
        }
        isWorking = true
        workingLabel = "Restoring your previous library…"
        progress = nil
        errorMessage = nil
        defer { isWorking = false; workingLabel = ""; progress = nil }
        do {
            safetyCopyDate = try await runWorker { worker in
                try worker.revertToSafetyCopy()
            }
            // The library no longer matches the iCloud backup; the next
            // backup (auto or manual) will snapshot the reverted library.
            // Keep the baseline so auto-backup is allowed to do that.
            await storeCurrentFingerprint(clear: true)
        } catch {
            errorMessage = error.localizedDescription
            safetyCopyDate = ICloudBackupWorker.safetyCopyDate(applicationSupport: applicationSupport)
        }
    }

    func deleteICloudBackup() async {
        guard !isWorking else { return }
        isWorking = true
        workingLabel = "Deleting iCloud backup…"
        progress = nil
        errorMessage = nil
        defer { isWorking = false; workingLabel = ""; progress = nil }
        do {
            try await runWorker { worker in
                try worker.deleteAllBackups()
            }
            manifests = []
            availability = .available
            UserDefaults.standard.removeObject(forKey: DefaultsKey.lastBackupID)
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fingerprint)
            UserDefaults.standard.removeObject(forKey: DefaultsKey.dismissedManifestID)
        } catch ICloudBackupError.signedOut {
            availability = .signedOut
        } catch ICloudBackupError.containerUnavailable {
            availability = .containerUnavailable
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func dismissFreshInstallOffer(backupID: String) {
        UserDefaults.standard.set(backupID, forKey: DefaultsKey.dismissedManifestID)
        freshInstallOffer = nil
    }

    // MARK: Private

    private func performBackup(force: Bool, isAutomatic: Bool) async {
        isWorking = true
        workingLabel = "Backing up to iCloud…"
        progress = nil
        if !isAutomatic { errorMessage = nil }
        defer { isWorking = false; workingLabel = ""; progress = nil }
        let baseline = UserDefaults.standard.string(forKey: DefaultsKey.lastBackupID)
        let deviceName = UIDevice.current.name
        do {
            let manifest = try await runWorker { worker in
                try worker.backUp(previousBackupID: baseline, force: force,
                                  deviceName: deviceName)
            }
            UserDefaults.standard.set(manifest.backupID, forKey: DefaultsKey.lastBackupID)
            await storeCurrentFingerprint()
            // A successful backup supersedes the pre-restore safety copy.
            await runWorkerOptional { worker in
                worker.clearSafetyCopy()
                return true
            }
            safetyCopyDate = nil
            errorMessage = nil
            await refreshManifestsAfterWork()
        } catch ICloudBackupError.newerBackupExists(let deviceName) {
            // Another device backed up between refresh and now.
            if !isAutomatic {
                errorMessage = ICloudBackupError.newerBackupExists(deviceName: deviceName).errorDescription
            }
            await refreshManifestsAfterWork()
        } catch {
            if !isAutomatic {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func refreshManifestsAfterWork() async {
        // isWorking is still true here, so refresh() would bail; list directly.
        if let found = try? await runWorker({ worker in try worker.listManifests() }) {
            manifests = found
            availability = .available
        }
    }

    private func storeCurrentFingerprint(clear: Bool = false) async {
        if clear {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.fingerprint)
            return
        }
        if let fingerprint = await runWorkerOptional({ worker in worker.currentFingerprint() }) {
            UserDefaults.standard.set(fingerprint, forKey: DefaultsKey.fingerprint)
        }
    }

    private func makeWorker() -> ICloudBackupWorker {
        ICloudBackupWorker(database: database, storage: storage,
                           applicationSupport: applicationSupport) { [weak self] label, fraction in
            Task { @MainActor [weak self] in
                guard let self, self.isWorking else { return }
                self.workingLabel = label
                self.progress = fraction
            }
        }
    }

    private func runWorker<T>(_ work: @escaping (ICloudBackupWorker) throws -> T) async throws -> T {
        let worker = makeWorker()
        return try await Task.detached(priority: .utility) {
            try work(worker)
        }.value
    }

    private func runWorkerOptional<T>(_ work: @escaping (ICloudBackupWorker) -> T?) async -> T? {
        let worker = makeWorker()
        return await Task.detached(priority: .utility) {
            work(worker)
        }.value
    }
}

// MARK: - Worker (runs off the main actor)

/// Blocking file/database work for backup and restore. Every method here is
/// synchronous and must be called off the main thread: resolving the iCloud
/// container URL in particular must never happen on the main thread.
final class ICloudBackupWorker {
    typealias Progress = (String, Double?) -> Void

    private let database: AppDatabase
    private let storage: BookStorage
    private let applicationSupport: URL
    private let progress: Progress
    private let fileManager = FileManager.default

    init(database: AppDatabase, storage: BookStorage, applicationSupport: URL,
         progress: @escaping Progress) {
        self.database = database
        self.storage = storage
        self.applicationSupport = applicationSupport
        self.progress = progress
    }

    // MARK: Container layout

    private struct Container {
        var root: URL
        var manifests: URL
        var files: URL
        var databases: URL
    }

    private func resolveContainer(createDirectories: Bool) throws -> Container {
        guard fileManager.ubiquityIdentityToken != nil else {
            throw ICloudBackupError.signedOut
        }
        guard let containerURL = fileManager.url(
            forUbiquityContainerIdentifier: ICloudBackupLogic.containerIdentifier) else {
            throw ICloudBackupError.containerUnavailable
        }
        let root = containerURL.appendingPathComponent("ReadingTrackerBackup", isDirectory: true)
        let container = Container(
            root: root,
            manifests: root.appendingPathComponent("Manifests", isDirectory: true),
            files: root.appendingPathComponent("Files", isDirectory: true),
            databases: root.appendingPathComponent("Databases", isDirectory: true))
        if createDirectories {
            for directory in [container.manifests, container.files, container.databases] {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }
        return container
    }

    // MARK: Listing backups

    func listManifests() throws -> [ICloudBackupManifest] {
        let container = try resolveContainer(createDirectories: false)
        return try listManifests(in: container)
    }

    private func listManifests(in container: Container) throws -> [ICloudBackupManifest] {
        // On a fresh device the backup folders may still be iCloud
        // placeholders; download them before concluding there is no backup.
        ensureDirectoryAvailable(container.root)
        ensureDirectoryAvailable(container.manifests)
        guard fileManager.fileExists(atPath: container.manifests.path) else { return [] }
        var manifests: [ICloudBackupManifest] = []
        for entry in try directoryEntries(at: container.manifests) where entry.realName.hasSuffix(".json") {
            // Manifests are small; download placeholders so the list is real.
            try ensureDownloaded(entry.realURL, displayName: "backup list", timeout: 60)
            let data = try coordinatedRead(entry.realURL)
            if let manifest = try? ICloudBackupLogic.decodeManifest(data) {
                manifests.append(manifest)
            }
        }
        return ICloudBackupLogic.sortedNewestFirst(manifests)
    }

    private struct DirectoryEntry {
        var realName: String
        var realURL: URL
        var isPlaceholder: Bool
    }

    /// Directory listing that understands iCloud placeholder files
    /// (".<name>.icloud" stands for a not-yet-downloaded "<name>").
    private func directoryEntries(at directory: URL) throws -> [DirectoryEntry] {
        let names = try coordinatedList(directory)
        var entries: [DirectoryEntry] = []
        var seen = Set<String>()
        for name in names {
            if let realName = ICloudBackupLogic.realName(forPlaceholderName: name) {
                guard seen.insert(realName).inserted else { continue }
                entries.append(DirectoryEntry(
                    realName: realName,
                    realURL: directory.appendingPathComponent(realName),
                    isPlaceholder: true))
            } else {
                guard seen.insert(name).inserted else { continue }
                entries.append(DirectoryEntry(
                    realName: name,
                    realURL: directory.appendingPathComponent(name),
                    isPlaceholder: false))
            }
        }
        return entries
    }

    private func entryExists(in directory: URL, name: String) -> Bool {
        if fileManager.fileExists(atPath: directory.appendingPathComponent(name).path) {
            return true
        }
        let placeholder = directory.appendingPathComponent(".\(name).icloud")
        return fileManager.fileExists(atPath: placeholder.path)
    }

    private func ensureDirectoryAvailable(_ directory: URL) {
        guard !fileManager.fileExists(atPath: directory.path) else { return }
        let placeholder = directory.deletingLastPathComponent()
            .appendingPathComponent(".\(directory.lastPathComponent).icloud")
        guard fileManager.fileExists(atPath: placeholder.path) else { return }
        try? fileManager.startDownloadingUbiquitousItem(at: directory)
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !fileManager.fileExists(atPath: directory.path) {
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// Make sure a container file is downloaded locally, waiting for iCloud
    /// if needed. Polling, not NSMetadataQuery: the file set is known.
    private func ensureDownloaded(_ url: URL, displayName: String, timeout: TimeInterval) throws {
        func isDownloaded() -> Bool {
            guard fileManager.fileExists(atPath: url.path) else { return false }
            let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            guard let status = values?.ubiquitousItemDownloadingStatus else { return true }
            return status == .current || status == .downloaded
        }
        if isDownloaded() { return }
        try fileManager.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isDownloaded() { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if isDownloaded() { return }
        throw ICloudBackupError.downloadTimedOut(displayName)
    }

    // MARK: Backup

    func backUp(previousBackupID: String?, force: Bool, deviceName: String) throws -> ICloudBackupManifest {
        let container = try resolveContainer(createDirectories: true)

        // Conflict guard, checked again here in case another device backed
        // up after the UI refreshed.
        let existing = try listManifests(in: container)
        if let newest = existing.first, newest.backupID != previousBackupID, !force {
            throw ICloudBackupError.newerBackupExists(deviceName: newest.deviceName)
        }

        let backupID = UUID().uuidString
        let createdAt = Date()
        let staging = try makeStagingDirectory()
        defer { try? fileManager.removeItem(at: staging) }

        progress("Preparing backup…", nil)
        let snapshot = try snapshotDatabase(to: staging.appendingPathComponent("library.sqlite"))
        let databaseHash = try sha256(ofFileAt: snapshot.url)
        let databaseSize = try fileSize(snapshot.url)

        let bookFiles = try listBookFiles()
        var fileEntries: [ICloudBackupManifest.FileEntry] = []
        var uniqueHashes: [String: URL] = [:]
        var uniqueBytes: Int64 = 0
        for (index, file) in bookFiles.enumerated() {
            progress("Checking book files…",
                     bookFiles.isEmpty ? nil : Double(index) / Double(bookFiles.count))
            let hash = try sha256(ofFileAt: file.url)
            fileEntries.append(.init(name: file.relativeName, sha256: hash, size: file.size))
            if uniqueHashes[hash] == nil {
                uniqueHashes[hash] = file.url
                uniqueBytes += file.size
            }
        }

        let presentNames = Set(bookFiles.map(\.relativeName))
        let missing = snapshot.referencedFileNames
            .filter { !presentNames.contains($0) }
            .sorted()

        // Copy only content the container does not already have.
        let toCopy = uniqueHashes.filter { !entryExists(in: container.files, name: $0.key) }
        var bytesToCopy = databaseSize
        for source in toCopy.values {
            bytesToCopy += (try? fileSize(source)) ?? 0
        }
        var bytesCopied: Int64 = 0
        for (hash, source) in toCopy.sorted(by: { $0.key < $1.key }) {
            progress("Uploading to iCloud…",
                     bytesToCopy > 0 ? Double(bytesCopied) / Double(bytesToCopy) : nil)
            let destination = container.files.appendingPathComponent(hash)
            do {
                try coordinatedCopy(from: source, to: destination)
            } catch {
                // Another device may have uploaded the same content first.
                if !entryExists(in: container.files, name: hash) { throw error }
            }
            bytesCopied += (try? fileSize(source)) ?? 0
        }

        progress("Uploading to iCloud…",
                 bytesToCopy > 0 ? Double(bytesCopied) / Double(bytesToCopy) : nil)
        let databaseFileName = "\(backupID).sqlite"
        try coordinatedCopy(from: snapshot.url,
                            to: container.databases.appendingPathComponent(databaseFileName))

        let preferences = try ICloudBackupLogic.encodePreferences(
            UserDefaults.standard.dictionaryRepresentation())
        let migrations = AppDatabase.migrator.migrations
        let manifest = ICloudBackupManifest(
            formatVersion: 1,
            backupID: backupID,
            createdAt: createdAt,
            deviceName: deviceName,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            schemaMigrationCount: migrations.count,
            lastMigrationName: migrations.last ?? "",
            previousBackupID: previousBackupID,
            bookCount: snapshot.bookCount,
            totalBytes: databaseSize + uniqueBytes,
            databaseFileName: databaseFileName,
            databaseSHA256: databaseHash,
            databaseSize: databaseSize,
            files: fileEntries.sorted { $0.name < $1.name },
            preferencesBase64: preferences,
            missingFileNames: missing)

        // Manifest last: this write is what makes the backup exist.
        progress("Finishing backup…", nil)
        let manifestData = try ICloudBackupLogic.encodeManifest(manifest)
        let manifestName = ICloudBackupLogic.manifestFileName(createdAt: createdAt, backupID: backupID)
        try coordinatedWrite(manifestData, to: container.manifests.appendingPathComponent(manifestName))

        try applyRetentionAndGarbageCollection(in: container, knownManifests: existing + [manifest])
        return manifest
    }

    private func applyRetentionAndGarbageCollection(
        in container: Container, knownManifests: [ICloudBackupManifest]) throws {
        let (kept, remove) = ICloudBackupLogic.retention(manifests: knownManifests)
        // Map backupID -> manifest file name on disk (placeholders included).
        let manifestEntries = try directoryEntries(at: container.manifests)
        for manifest in remove {
            if let entry = manifestEntries.first(where: { $0.realName.contains(manifest.backupID) }) {
                try? coordinatedRemove(entry.realURL)
            }
            try? coordinatedRemove(container.databases.appendingPathComponent(manifest.databaseFileName))
        }

        let now = Date()
        let referencedHashes = Set(kept.flatMap { $0.files.map(\.sha256) })
        let storedFiles = try directoryEntries(at: container.files)
            .filter { !$0.isPlaceholder }
            .map { ICloudBackupLogic.StoredFileInfo(
                name: $0.realName, modifiedAt: modificationDate($0.realURL) ?? now) }
        for hash in ICloudBackupLogic.garbageCollectionCandidates(
            stored: storedFiles, referenced: referencedHashes, now: now) {
            try? coordinatedRemove(container.files.appendingPathComponent(hash))
        }

        // Orphaned database snapshots from backups that never committed.
        let referencedDatabases = Set(kept.map(\.databaseFileName))
        let storedDatabases = try directoryEntries(at: container.databases)
            .filter { !$0.isPlaceholder }
            .map { ICloudBackupLogic.StoredFileInfo(
                name: $0.realName, modifiedAt: modificationDate($0.realURL) ?? now) }
        for name in ICloudBackupLogic.garbageCollectionCandidates(
            stored: storedDatabases, referenced: referencedDatabases, now: now) {
            try? coordinatedRemove(container.databases.appendingPathComponent(name))
        }
    }

    func deleteAllBackups() throws {
        let container = try resolveContainer(createDirectories: false)
        if fileManager.fileExists(atPath: container.root.path)
            || entryExists(in: container.root.deletingLastPathComponent(),
                           name: container.root.lastPathComponent) {
            try coordinatedRemove(container.root)
        }
    }

    // MARK: Restore

    /// Download, verify, migrate, then apply a backup. Nothing on this
    /// device changes until every byte has been verified. Returns the date
    /// of the safety copy of the library that was replaced.
    func restore(_ manifest: ICloudBackupManifest) throws -> Date {
        guard manifest.schemaMigrationCount <= AppDatabase.migrator.migrations.count else {
            throw ICloudBackupError.backupFromNewerApp
        }
        // File names come from the manifest; never let one escape Books/.
        func isSafeRelativeName(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix("/")
                && !name.split(separator: "/").contains("..")
        }
        guard isSafeRelativeName(manifest.databaseFileName),
              manifest.files.allSatisfy({ isSafeRelativeName($0.name) }) else {
            throw ICloudBackupError.corruptBackup(
                "The backup in iCloud is damaged, so nothing was restored.")
        }
        let container = try resolveContainer(createDirectories: false)
        let staging = try makeStagingDirectory()
        defer { try? fileManager.removeItem(at: staging) }

        let totalBytes = max(manifest.totalBytes, 1)
        var downloadedBytes: Int64 = 0

        // Database snapshot.
        progress("Downloading backup…", 0)
        let remoteDatabase = container.databases.appendingPathComponent(manifest.databaseFileName)
        try ensureDownloaded(remoteDatabase, displayName: "the backup database", timeout: 300)
        let stagedDatabase = staging.appendingPathComponent("library.sqlite")
        try coordinatedCopy(from: remoteDatabase, to: stagedDatabase)
        guard try sha256(ofFileAt: stagedDatabase) == manifest.databaseSHA256 else {
            throw ICloudBackupError.corruptBackup(
                "The backup database in iCloud is damaged, so nothing was restored.")
        }
        downloadedBytes += manifest.databaseSize
        progress("Downloading backup…", Double(downloadedBytes) / Double(totalBytes))

        // Book/cover files, verified before anything is applied.
        let stagedBooks = staging.appendingPathComponent("Books", isDirectory: true)
        try fileManager.createDirectory(at: stagedBooks, withIntermediateDirectories: true)
        var stagedByHash: [String: URL] = [:]
        var stagedNames = Set<String>()
        for entry in manifest.files {
            // Books/ is flat; older manifests may carry a mangled path
            // prefix in the name, so restore by file name only.
            let fileName = (entry.name as NSString).lastPathComponent
            guard stagedNames.insert(fileName).inserted else { continue }
            let destination = stagedBooks.appendingPathComponent(fileName)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let alreadyStaged = stagedByHash[entry.sha256] {
                try fileManager.copyItem(at: alreadyStaged, to: destination)
                continue
            }
            let remote = container.files.appendingPathComponent(entry.sha256)
            try ensureDownloaded(remote, displayName: entry.name, timeout: 600)
            try coordinatedCopy(from: remote, to: destination)
            guard try sha256(ofFileAt: destination) == entry.sha256 else {
                throw ICloudBackupError.corruptBackup(
                    "\(entry.name) in the iCloud backup is damaged, so nothing was restored.")
            }
            stagedByHash[entry.sha256] = destination
            downloadedBytes += entry.size
            progress("Downloading backup…",
                     min(Double(downloadedBytes) / Double(totalBytes), 1))
        }

        let preferences = try ICloudBackupLogic.decodePreferences(base64: manifest.preferencesBase64)

        // Migrate an older snapshot up to this app's schema before applying.
        progress("Preparing library…", nil)
        try migrateStagedDatabase(at: stagedDatabase, in: staging)

        return try applyStagedLibrary(databasePath: stagedDatabase.path,
                                      stagedBooksDirectory: stagedBooks,
                                      preferences: preferences)
    }

    func revertToSafetyCopy() throws -> Date {
        let safety = safetyDirectory
        guard fileManager.fileExists(atPath: safety.appendingPathComponent("library.sqlite").path) else {
            throw ICloudBackupError.corruptBackup("There is no previous library to go back to.")
        }
        // Stage a copy first: applying replaces the safety copy with the
        // current library, so the source must not live inside it.
        let staging = try makeStagingDirectory()
        defer { try? fileManager.removeItem(at: staging) }
        let stagedDatabase = staging.appendingPathComponent("library.sqlite")
        try fileManager.copyItem(
            at: safety.appendingPathComponent("library.sqlite"), to: stagedDatabase)
        let stagedBooks = staging.appendingPathComponent("Books", isDirectory: true)
        let safetyBooks = safety.appendingPathComponent("Books", isDirectory: true)
        if fileManager.fileExists(atPath: safetyBooks.path) {
            try fileManager.copyItem(at: safetyBooks, to: stagedBooks)
        } else {
            try fileManager.createDirectory(at: stagedBooks, withIntermediateDirectories: true)
        }
        var preferences: [String: Any] = [:]
        let preferencesURL = safety.appendingPathComponent("preferences.plist")
        if let data = try? Data(contentsOf: preferencesURL),
           let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let dictionary = object as? [String: Any] {
            preferences = ICloudBackupLogic.filteredPreferences(dictionary)
        }
        progress("Restoring your previous library…", nil)
        return try applyStagedLibrary(databasePath: stagedDatabase.path,
                                      stagedBooksDirectory: stagedBooks,
                                      preferences: preferences)
    }

    /// Open the staged snapshot as an AppDatabase so GRDB migrations bring it
    /// to the current schema, then close it. The file must be named
    /// library.sqlite inside its own directory for onDisk(directory:).
    private func migrateStagedDatabase(at stagedDatabase: URL, in staging: URL) throws {
        let migrateDirectory = staging.appendingPathComponent("Migrate", isDirectory: true)
        try fileManager.createDirectory(at: migrateDirectory, withIntermediateDirectories: true)
        let migratePath = migrateDirectory.appendingPathComponent("library.sqlite")
        try fileManager.moveItem(at: stagedDatabase, to: migratePath)
        do {
            let staged = try AppDatabase.onDisk(directory: migrateDirectory)
            let integrity = try staged.writer.read { db in
                try String.fetchOne(db, sql: "PRAGMA integrity_check")
            }
            try? staged.writer.close()
            guard integrity == "ok" else {
                throw ICloudBackupError.corruptBackup(
                    "The backup database in iCloud is damaged, so nothing was restored.")
            }
        } catch let error as ICloudBackupError {
            throw error
        } catch {
            throw ICloudBackupError.corruptBackup(
                "The backup could not be opened by this version of the app, so nothing was restored.")
        }
        try fileManager.moveItem(at: migratePath, to: stagedDatabase)
        // Remove any journal sidecars so only the migrated file is applied.
        for suffix in ["-wal", "-shm", "-journal"] {
            try? fileManager.removeItem(atPath: migratePath.path + suffix)
        }
    }

    /// Replace this device's library with a staged one, keeping a safety
    /// copy of what was here. Rolls back from the safety copy on failure.
    private func applyStagedLibrary(databasePath: String,
                                    stagedBooksDirectory: URL,
                                    preferences: [String: Any]) throws -> Date {
        progress("Replacing library on this device…", nil)
        let safetyDate = try makeSafetyCopy()
        do {
            // Swap book files: old Books is already moved into the safety
            // copy, so the staged folder takes its place.
            if fileManager.fileExists(atPath: storage.directory.path) {
                try fileManager.removeItem(at: storage.directory)
            }
            try fileManager.moveItem(at: stagedBooksDirectory, to: storage.directory)
            try replaceDatabaseContents(withSnapshotAt: databasePath)
            applyPreferences(preferences)
            return safetyDate
        } catch {
            rollbackFromSafetyCopy()
            throw error
        }
    }

    private func rollbackFromSafetyCopy() {
        let safety = safetyDirectory
        let safetyBooks = safety.appendingPathComponent("Books", isDirectory: true)
        if fileManager.fileExists(atPath: safetyBooks.path) {
            try? fileManager.removeItem(at: storage.directory)
            try? fileManager.copyItem(at: safetyBooks, to: storage.directory)
        }
        let safetyDatabase = safety.appendingPathComponent("library.sqlite")
        if fileManager.fileExists(atPath: safetyDatabase.path) {
            try? replaceDatabaseContents(withSnapshotAt: safetyDatabase.path)
        }
        let preferencesURL = safety.appendingPathComponent("preferences.plist")
        if let data = try? Data(contentsOf: preferencesURL),
           let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let dictionary = object as? [String: Any] {
            applyPreferences(ICloudBackupLogic.filteredPreferences(dictionary))
        }
    }

    /// Replace every table's contents in the live database with the
    /// snapshot's, in one transaction, without swapping the database object
    /// (live GRDB observations keep working and refresh the UI).
    private func replaceDatabaseContents(withSnapshotAt path: String) throws {
        try database.writer.barrierWriteWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS backup_restore", arguments: [path])
            do {
                try db.execute(sql: "PRAGMA foreign_keys = OFF")
                let snapshotTables = try String.fetchAll(db, sql: """
                    SELECT name FROM backup_restore.sqlite_master
                    WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                    ORDER BY name
                    """)
                let liveTables = try String.fetchAll(db, sql: """
                    SELECT name FROM main.sqlite_master
                    WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                    ORDER BY name
                    """)
                guard snapshotTables == liveTables else {
                    throw ICloudBackupError.corruptBackup(
                        "The backup does not match this version of the app, so nothing was restored.")
                }
                try db.execute(sql: "BEGIN IMMEDIATE")
                do {
                    for table in liveTables {
                        let columns = try columnNames(db, schema: "main", table: table)
                        let columnList = columns.map(quotedIdentifier).joined(separator: ", ")
                        try db.execute(sql: "DELETE FROM \(quotedIdentifier(table))")
                        try db.execute(sql: """
                            INSERT INTO \(quotedIdentifier(table)) (\(columnList))
                            SELECT \(columnList) FROM backup_restore.\(quotedIdentifier(table))
                            """)
                    }
                    // AUTOINCREMENT bookkeeping, if either side has it.
                    let hasSequence = try Int.fetchOne(db, sql: """
                        SELECT COUNT(*) FROM backup_restore.sqlite_master
                        WHERE type = 'table' AND name = 'sqlite_sequence'
                        """) ?? 0
                    let liveHasSequence = try Int.fetchOne(db, sql: """
                        SELECT COUNT(*) FROM main.sqlite_master
                        WHERE type = 'table' AND name = 'sqlite_sequence'
                        """) ?? 0
                    if hasSequence > 0, liveHasSequence > 0 {
                        try db.execute(sql: "DELETE FROM sqlite_sequence")
                        try db.execute(sql: """
                            INSERT INTO sqlite_sequence (name, seq)
                            SELECT name, seq FROM backup_restore.sqlite_sequence
                            """)
                    }
                    let violations = try Row.fetchAll(db, sql: "PRAGMA foreign_key_check")
                    guard violations.isEmpty else {
                        throw ICloudBackupError.corruptBackup(
                            "The backup failed a consistency check, so nothing was restored.")
                    }
                    let integrity = try String.fetchOne(db, sql: "PRAGMA main.integrity_check")
                    guard integrity == "ok" else {
                        throw ICloudBackupError.corruptBackup(
                            "The backup failed a consistency check, so nothing was restored.")
                    }
                    try db.execute(sql: "COMMIT")
                } catch {
                    try? db.execute(sql: "ROLLBACK")
                    throw error
                }
                try db.execute(sql: "PRAGMA foreign_keys = ON")
                try db.execute(sql: "DETACH DATABASE backup_restore")
            } catch {
                try? db.execute(sql: "PRAGMA foreign_keys = ON")
                try? db.execute(sql: "DETACH DATABASE backup_restore")
                throw error
            }
        }
        // A normal write transaction so GRDB observations (library list,
        // shelves, widget snapshot) definitely refresh after the raw swap.
        try? database.writer.write { db in
            try db.execute(sql: "UPDATE book SET title = title WHERE 0")
        }
    }

    private func columnNames(_ db: Database, schema: String, table: String) throws -> [String] {
        try Row.fetchAll(db, sql: "PRAGMA \(schema).table_info(\(quotedIdentifier(table)))")
            .compactMap { row -> String? in
                let name: String? = row["name"]
                return name
            }
    }

    private func quotedIdentifier(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private func applyPreferences(_ preferences: [String: Any]) {
        let defaults = UserDefaults.standard
        for key in ICloudBackupLogic.preferenceAllowlist {
            if let value = preferences[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        // Prefixed keys (in-progress stopwatch sessions): replace the whole
        // set, so sessions from the replaced library do not linger.
        for key in defaults.dictionaryRepresentation().keys
        where ICloudBackupLogic.preferenceKeyPrefixes.contains(where: { key.hasPrefix($0) }) {
            defaults.removeObject(forKey: key)
        }
        for (key, value) in preferences
        where ICloudBackupLogic.preferenceKeyPrefixes.contains(where: { key.hasPrefix($0) }) {
            defaults.set(value, forKey: key)
        }
    }

    // MARK: Safety copy

    private var safetyDirectory: URL {
        applicationSupport.appendingPathComponent("ICloudBackupSafety", isDirectory: true)
    }

    static func safetyCopyDate(applicationSupport: URL) -> Date? {
        let meta = applicationSupport
            .appendingPathComponent("ICloudBackupSafety", isDirectory: true)
            .appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: meta),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let timestamp = dictionary["createdAt"] as? Double else {
            return nil
        }
        return Date(timeIntervalSince1970: timestamp)
    }

    func clearSafetyCopy() {
        try? fileManager.removeItem(at: safetyDirectory)
    }

    /// Snapshot the current library (database, settings, and the Books
    /// folder moved aside) so a restore can be undone.
    private func makeSafetyCopy() throws -> Date {
        let safety = safetyDirectory
        try? fileManager.removeItem(at: safety)
        try fileManager.createDirectory(at: safety, withIntermediateDirectories: true)
        _ = try snapshotDatabase(to: safety.appendingPathComponent("library.sqlite"))
        let preferences = ICloudBackupLogic.filteredPreferences(
            UserDefaults.standard.dictionaryRepresentation())
        let preferencesData = try PropertyListSerialization.data(
            fromPropertyList: preferences, format: .binary, options: 0)
        try preferencesData.write(to: safety.appendingPathComponent("preferences.plist"))
        let createdAt = Date()
        let meta = try JSONSerialization.data(
            withJSONObject: ["createdAt": createdAt.timeIntervalSince1970])
        try meta.write(to: safety.appendingPathComponent("meta.json"))
        // Moving Books aside is last: if anything above fails, the library
        // on this device is untouched.
        if fileManager.fileExists(atPath: storage.directory.path) {
            try fileManager.moveItem(
                at: storage.directory,
                to: safety.appendingPathComponent("Books", isDirectory: true))
        }
        try? fileManager.createDirectory(at: storage.directory, withIntermediateDirectories: true)
        return createdAt
    }

    // MARK: Database snapshot

    private struct DatabaseSnapshot {
        var url: URL
        var bookCount: Int
        var referencedFileNames: [String]
    }

    /// Consistent copy of the live database via GRDB's backup API
    /// (DatabaseReader.backup(to:)), falling back to VACUUM INTO if the
    /// writer is ever not a DatabaseQueue.
    private func snapshotDatabase(to destination: URL) throws -> DatabaseSnapshot {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        if let queue = database.writer as? DatabaseQueue {
            let destinationQueue = try DatabaseQueue(path: destination.path)
            try queue.backup(to: destinationQueue)
            let info = try readSnapshotInfo(destinationQueue)
            try destinationQueue.close()
            return DatabaseSnapshot(url: destination, bookCount: info.bookCount,
                                    referencedFileNames: info.referencedFileNames)
        }
        let escapedPath = destination.path.replacingOccurrences(of: "'", with: "''")
        try database.writer.barrierWriteWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO '\(escapedPath)'")
        }
        let queue = try DatabaseQueue(path: destination.path)
        let info = try readSnapshotInfo(queue)
        try queue.close()
        return DatabaseSnapshot(url: destination, bookCount: info.bookCount,
                                referencedFileNames: info.referencedFileNames)
    }

    private func readSnapshotInfo(_ queue: DatabaseQueue) throws
        -> (bookCount: Int, referencedFileNames: [String]) {
        try queue.read { db in
            let bookCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM book") ?? 0
            var names = Set<String>()
            for row in try Row.fetchAll(db, sql: "SELECT fileName, coverFileName FROM book") {
                let fileName: String? = row["fileName"]
                if let fileName, !fileName.isEmpty {
                    names.insert(fileName)
                }
                let cover: String? = row["coverFileName"]
                if let cover, !cover.isEmpty {
                    names.insert(cover)
                }
            }
            return (bookCount, Array(names))
        }
    }

    // MARK: Fingerprint

    func currentFingerprint() -> String? {
        let databaseNames = ["library.sqlite", "library.sqlite-wal"]
        let databaseEntries = databaseNames.compactMap { name -> ICloudBackupLogic.FingerprintEntry? in
            let url = applicationSupport.appendingPathComponent(name)
            guard let size = try? fileSize(url) else { return nil }
            return .init(name: name, size: size,
                         modifiedAt: modificationDate(url) ?? Date(timeIntervalSince1970: 0))
        }
        guard !databaseEntries.isEmpty,
              let bookFiles = try? listBookFiles() else {
            return nil
        }
        let bookEntries = bookFiles.map {
            ICloudBackupLogic.FingerprintEntry(name: $0.relativeName, size: $0.size,
                                               modifiedAt: $0.modifiedAt)
        }
        return ICloudBackupLogic.fingerprint(databaseEntries: databaseEntries,
                                             bookEntries: bookEntries)
    }

    // MARK: Files

    private struct BookFile {
        var relativeName: String
        var url: URL
        var size: Int64
        var modifiedAt: Date
    }

    private func listBookFiles() throws -> [BookFile] {
        guard fileManager.fileExists(atPath: storage.directory.path) else { return [] }
        var files: [BookFile] = []
        guard let enumerator = fileManager.enumerator(
            at: storage.directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else {
            return []
        }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true else { continue }
            let relative = ICloudBackupLogic.relativeName(
                filePath: url.path, directoryPath: storage.directory.path)
            files.append(BookFile(
                relativeName: relative,
                url: url,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate ?? Date(timeIntervalSince1970: 0)))
        }
        return files.sorted { $0.relativeName < $1.relativeName }
    }

    private func makeStagingDirectory() throws -> URL {
        // Inside Application Support: same volume as Books (so moves are
        // renames) and never purged mid-restore like temporary files can be.
        let directory = applicationSupport.appendingPathComponent(
            "ICloudBackupStaging-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func sha256(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func fileSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
    }

    // MARK: NSFileCoordinator wrappers

    private func coordinatedRead(_ url: URL) throws -> Data {
        var result: Result<Data, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        return try result!.get()
    }

    private func coordinatedList(_ directory: URL) throws -> [String] {
        var result: Result<[String], Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: [], error: &coordinationError) { readURL in
            result = Result { try FileManager.default.contentsOfDirectory(atPath: readURL.path) }
        }
        if let coordinationError { throw coordinationError }
        return try result!.get()
    }

    private func coordinatedWrite(_ data: Data, to url: URL) throws {
        var result: Result<Void, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError) { writeURL in
            result = Result { try data.write(to: writeURL, options: .atomic) }
        }
        if let coordinationError { throw coordinationError }
        try result!.get()
    }

    private func coordinatedCopy(from source: URL, to destination: URL) throws {
        var result: Result<Void, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(
            writingItemAt: destination, options: .forReplacing, error: &coordinationError) { writeURL in
            result = Result {
                if FileManager.default.fileExists(atPath: writeURL.path) {
                    try FileManager.default.removeItem(at: writeURL)
                }
                try FileManager.default.copyItem(at: source, to: writeURL)
            }
        }
        if let coordinationError { throw coordinationError }
        try result!.get()
    }

    private func coordinatedRemove(_ url: URL) throws {
        var result: Result<Void, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(
            writingItemAt: url, options: .forDeleting, error: &coordinationError) { writeURL in
            result = Result {
                if FileManager.default.fileExists(atPath: writeURL.path) {
                    try FileManager.default.removeItem(at: writeURL)
                } else {
                    // Placeholder only: removing it deletes the iCloud file.
                    let placeholder = writeURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(writeURL.lastPathComponent).icloud")
                    if FileManager.default.fileExists(atPath: placeholder.path) {
                        try FileManager.default.removeItem(at: placeholder)
                    }
                }
            }
        }
        if let coordinationError { throw coordinationError }
        try result!.get()
    }
}
