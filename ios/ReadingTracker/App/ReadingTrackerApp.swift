import SwiftUI

@main
struct ReadingTrackerApp: App {
    @StateObject private var environment: AppEnvironment
    @StateObject private var library: LibraryModel
    @ObservedObject private var backup: ICloudBackupManager
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Roomy cover cache so discovery/detail covers survive between opens
        // instead of re-downloading (default disk cache is only ~10 MB).
        URLCache.shared = URLCache(memoryCapacity: 50 * 1024 * 1024,
                                   diskCapacity: 200 * 1024 * 1024)
        let environment = AppEnvironment.live()
        _environment = StateObject(wrappedValue: environment)
        _library = StateObject(wrappedValue: LibraryModel(environment: environment))
        _backup = ObservedObject(wrappedValue: environment.backup)
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(model: library)
                .tint(AppPalette.accent)
                .environmentObject(environment)
                .task {
                    await environment.backup.checkOnLaunch()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background {
                        environment.backup.backupInBackgroundIfNeeded()
                    }
                }
                // Fresh install with a backup in iCloud: offer to restore it.
                .alert("Restore your library?",
                       isPresented: Binding(
                        get: { backup.freshInstallOffer != nil },
                        set: { if !$0 { backup.freshInstallOffer = nil } }),
                       presenting: backup.freshInstallOffer) { manifest in
                    Button("Restore") {
                        Task { await backup.restore(manifest) }
                    }
                    Button("Not Now", role: .cancel) {
                        backup.dismissFreshInstallOffer(backupID: manifest.backupID)
                    }
                } message: { manifest in
                    Text("A backup from \(manifest.deviceName) (\(manifest.createdAt.formatted(date: .abbreviated, time: .shortened)), \(manifest.bookCount) books) is in iCloud. Restoring replaces the library on this device. Hardcover will need to be reconnected and the voice model downloaded again.")
                }
                #if DEBUG
                .preferredColorScheme(testAppearance)
                #endif
                // "Open in Reading Tracker" from Files, Mail, Safari or AirDrop.
                .onOpenURL { url in
                    if url.scheme == "readingtracker", url.host == "continue",
                       let bookId = url.pathComponents.dropFirst().first {
                        library.pendingContinueBookId = bookId
                    } else {
                        library.importFiles([url])
                    }
                }
                .task {
                    await environment.importer.backfillHardcoverReadingMetadata()
                    await environment.retryUnclassifiedGenresIfNeeded()
                    await environment.importer.backfillCommunityRatings()
                    await environment.database.backfillBookEmbeddings()
                }
                .task {
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-hardcover-smoke-test") {
                        await HardcoverSmokeTest.run()
                    }
                    if ProcessInfo.processInfo.arguments.contains("-genre-model-smoke-test") {
                        await GenreModelSmokeTest.run()
                    }
                    if ProcessInfo.processInfo.arguments.contains("-import-samples") {
                        let copies = ProcessInfo.processInfo.arguments.contains("-layout-samples") ? 3 : 1
                        for _ in 0..<copies { await environment.importDebugFixtures() }
                    }
                    #endif
                }
        }
    }

    #if DEBUG
    private var testAppearance: ColorScheme? {
        switch ProcessInfo.processInfo.environment["UITEST_APPEARANCE"] {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }
    #endif
}
