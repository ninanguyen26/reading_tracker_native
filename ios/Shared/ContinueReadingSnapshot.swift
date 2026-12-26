import Foundation

/// What the Continue Reading widget shows: the last opened book's cover,
/// percentage, and estimated time left. The app writes this into the App
/// Group whenever the library changes; the widget only reads it.
struct ContinueReadingSnapshot: Codable, Equatable {
    var bookId: String
    /// 0...1
    var progression: Double
    /// Estimated minutes left, nil when no pace is known yet.
    var minutesLeft: Double?
    /// Cover thumbnail file name inside the App Group container, if any.
    /// The app writes a pre-downscaled thumbnail there, never the
    /// full-size cover, so the widget extension never decodes a large
    /// image.
    var coverFileName: String?

    /// Longest edge, in pixels, of the cover thumbnail. The widget shows
    /// the cover at most 104pt tall, so 400px covers @3x with headroom.
    static let coverThumbnailMaxPixelDimension = 400

    static let appGroup = "group.com.apphibian-llc.readingtracker"
    private static let defaultsKey = "continue-reading-snapshot"

    static var groupContainer: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    var coverURL: URL? {
        guard let coverFileName else { return nil }
        return Self.groupContainer?.appendingPathComponent(coverFileName)
    }

    static func load() -> ContinueReadingSnapshot? {
        guard let data = UserDefaults(suiteName: appGroup)?.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(ContinueReadingSnapshot.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults(suiteName: Self.appGroup)?.set(data, forKey: Self.defaultsKey)
    }

    static func clear() {
        UserDefaults(suiteName: appGroup)?.removeObject(forKey: defaultsKey)
    }
}
