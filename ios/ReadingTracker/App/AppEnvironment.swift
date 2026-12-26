import Foundation

/// The app's shared services, created once at launch.
@MainActor
final class AppEnvironment: ObservableObject {
    let database: AppDatabase
    let storage: BookStorage
    let importer: BookImporter
    let backup: ICloudBackupManager
    private var retryingGenres = false

    init(database: AppDatabase, storage: BookStorage,
         applicationSupport: URL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        self.database = database
        self.storage = storage
        self.importer = BookImporter(database: database, storage: storage)
        self.backup = ICloudBackupManager(
            database: database, storage: storage,
            applicationSupport: applicationSupport) {
            // Restore must not run under an active voice-read session.
            let controller = VoiceReadController.shared
            guard controller.bookID != nil else { return false }
            switch controller.state {
            case .playing, .paused, .downloading:
                return true
            default:
                return false
            }
        }
    }

    func retryUnclassifiedGenresIfNeeded() async {
        let key = "hardcover-genre-reclassification-v2" // v2: retry after genre-model diagnostics (2026-12-16)
        guard !retryingGenres, !UserDefaults.standard.bool(forKey: key) else { return }
        retryingGenres = true
        defer { retryingGenres = false }
        if (try? await importer.retryUnclassifiedGenres()) == true, !Task.isCancelled {
            UserDefaults.standard.set(true, forKey: key)
        }
    }

    static func live() -> AppEnvironment {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if DEBUG
        // UI tests start from an empty library with default settings.
        if ProcessInfo.processInfo.arguments.contains("-reset-library") {
            try? FileManager.default.removeItem(at: support)
            if let bundleID = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: bundleID)
            }
        }
        #endif
        do {
            return AppEnvironment(database: try .onDisk(directory: support), storage: .default,
                                  applicationSupport: support)
        } catch {
            // Without its database the app can't work at all; this only happens
            // if the device is out of space or the file is damaged.
            fatalError("Could not open the library database: \(error)")
        }
    }

    #if DEBUG
    /// Adds the bundled sample books, for UI tests and previews.
    func importDebugFixtures() async {
        let urls = Bundle.main.urls(forResourcesWithExtension: nil, subdirectory: "DebugFixtures") ?? []
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            _ = try? await importer.importBook(from: url)
        }
    }
    #endif
}
