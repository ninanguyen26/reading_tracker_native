import SwiftUI

@main
struct ReadingTrackerApp: App {
    @StateObject private var environment: AppEnvironment
    @StateObject private var library: LibraryModel

    init() {
        // Roomy cover cache so discovery/detail covers survive between opens
        // instead of re-downloading (default disk cache is only ~10 MB).
        URLCache.shared = URLCache(memoryCapacity: 50 * 1024 * 1024,
                                   diskCapacity: 200 * 1024 * 1024)
        let environment = AppEnvironment.live()
        _environment = StateObject(wrappedValue: environment)
        _library = StateObject(wrappedValue: LibraryModel(environment: environment))
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(model: library)
                .tint(AppPalette.accent)
                .environmentObject(environment)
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
