import Foundation
import GRDB

enum BookFormat: String, Codable, DatabaseValueConvertible, Sendable {
    case epub
    case pdf
    case physical
    /// No copy at all: added from search/discovery to rate and log.
    case none

    var fileExtension: String {
        switch self {
        case .epub, .pdf: rawValue
        case .physical, .none: ""
        }
    }
    var label: String {
        switch self {
        case .epub, .pdf: rawValue.uppercased()
        case .physical: "Physical"
        case .none: ""
        }
    }
    /// No file to open: reading happens off-device (stopwatch sessions).
    var isFileless: Bool { self == .physical || self == .none }
}

enum ReadingStatus: String, Codable, CaseIterable, Identifiable, DatabaseValueConvertible, Sendable {
    case tbr, reading, finished, dnf

    var id: String { rawValue }

    var label: String {
        switch self {
        case .tbr: "TBR"
        case .reading: "Reading"
        case .finished: "Finished"
        case .dnf: "DNF"
        }
    }
}

enum BookMood: String, Codable, CaseIterable, Sendable {
    case adventurous, challenging, dark, emotional, funny, hopeful, informative, inspiring
    case lighthearted, mysterious, reflective, relaxing, sad, tense
}

/// One embedded series membership, including fractional positions such as 2.5.
struct BookSeries: Codable, Hashable, Sendable {
    var name: String
    var position: Double?
}

/// One source's community rating: average out of 5 and how many ratings.
struct CommunityRating: Sendable {
    var average: Double
    var count: Int
}

/// Splits "Title: Subtitle" and normalizes titles/authors for matching,
/// so a subtitle never breaks identity across sources.
enum BookTitle {
    static func split(_ full: String) -> (title: String, subtitle: String?) {
        let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return (trimmed, nil) }
        let title = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
        let subtitle = String(trimmed[trimmed.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, !subtitle.isEmpty else { return (trimmed, nil) }
        return (title, subtitle)
    }

    static func normalizedMainTitle(_ full: String) -> String {
        normalized(split(full).title)
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// A book in the library. The file itself lives in `BookStorage`.
struct Book: Codable, Identifiable, Hashable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "book"

    var id: String
    var title: String
    /// Kept in the data, shown nowhere.
    var subtitle: String? = nil
    var author: String
    var format: BookFormat
    /// File name inside the books folder
    var fileName: String
    /// Cover image file name inside the books folder, if the book has one
    var coverFileName: String?
    /// Embedded metadata, optionally supplemented by confirmed catalog lookups.
    /// Arrays and dictionaries are stored as JSON by GRDB.
    var description: String? = nil
    var series: [BookSeries] = []
    var subjects: [String] = []
    /// BCP 47 language tags supplied by the publication, e.g. "en" or "vi".
    var languages: [String] = []
    var isbn: String? = nil
    var publisher: String? = nil
    var embeddedEditionYear: Int? = nil
    var didReadEmbeddedEditionYear: Bool = false
    var hardcoverPublicationYears: HardcoverPublicationYears? = nil
    var publicationYear: (label: String, year: Int, sourceURL: String?)? {
        if let release = hardcoverPublicationYears?.release {
            return ("Release Year", release.year, release.sourceURL)
        }
        if let embeddedEditionYear { return ("Edition Year", embeddedEditionYear, nil) }
        if let edition = hardcoverPublicationYears?.edition {
            return ("Edition Year", edition.year, edition.sourceURL)
        }
        return nil
    }
    var openLibraryWorkKey: String? = nil
    var openLibraryEditionKey: String? = nil
    /// Each enriched field's catalog record, preserving provenance across lookups.
    var openLibraryFields: [String: String] = [:]
    var hardcoverBookID: Int? = nil
    var hardcoverGenres: [String] = []
    // Nil means the catalog has yet to report this category. An empty array records a completed lookup.
    var hardcoverMoods: [String]? = nil
    var hardcoverContentWarnings: [String]? = nil
    var hardcoverRating: Double? = nil
    var hardcoverRatingsCount: Int? = nil
    var openLibraryRating: Double? = nil
    var openLibraryRatingsCount: Int? = nil
    var googleBooksRating: Double? = nil
    var googleBooksRatingsCount: Int? = nil
    /// Last time Open Library / Google Books ratings were checked (nil = never).
    var communityRatingsUpdatedAt: Date? = nil
    /// Count-weighted average across Hardcover, Open Library, and Google Books.
    var communityRating: (average: Double, count: Int)? {
        let parts: [(Double, Int)] = [
            (hardcoverRating, hardcoverRatingsCount),
            (openLibraryRating, openLibraryRatingsCount),
            (googleBooksRating, googleBooksRatingsCount)
        ].compactMap { average, count in
            guard let average, let count, count > 0, average > 0 else { return nil }
            return (average, count)
        }
        let total = parts.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return nil }
        return (parts.reduce(0) { $0 + $1.0 * Double($1.1) } / Double(total), total)
    }
    /// Free-form tags, seeded from Google Books categories that don't map to a known genre. User-editable.
    var tags: [String] = []
    var needsHardcoverReadingMetadata: Bool {
        hardcoverMoods == nil || hardcoverContentWarnings == nil || hardcoverRatingsCount == nil
    }
    var hardcoverFields: [String: String] = [:]
    /// Each Google Books-filled field's volume link, same provenance pattern as above.
    var googleBooksFields: [String: String] = [:]
    var genres: [BookGenre] = []
    /// "manual", "subjects", "hardcover", "onDevice", or "outOfTaxonomy".
    /// An empty manual or out-of-taxonomy selection is deliberately unclassified.
    var genreSource: String? = nil
    var isAutomaticallyUnclassified: Bool {
        genres.isEmpty && genreSource != "manual" && genreSource != "outOfTaxonomy"
    }
    var pageCount: Int? = nil
    var pageCountSource: BookPageSource? = nil
    var pageCountEditionKey: String? = nil
    var size: Int64
    var addedAt: Date
    var lastOpenedAt: Date?
    /// Where the reader left off: a Readium `Locator` as JSON
    var locator: String?
    /// 0…1 through the whole book
    var progression: Double
    var readingStatus: ReadingStatus = .tbr
    var startedReadingAt: Date? = nil
    var finishedReadingAt: Date? = nil
    var didNotFinishAt: Date? = nil
    /// 1…20 quarter stars, or nil when unrated.
    var personalRatingQuarterStars: Int? = nil
    var personalRatingUpdatedAt: Date? = nil
    var personalThoughts: String? = nil
    var personalMoods: [BookMood]? = nil
    var fileHash: String? = nil
    /// Per-book voice-read voice; nil uses the Settings default.
    var voiceReadVoice: String? = nil

    enum Columns {
        static let title = Column(CodingKeys.title)
        static let author = Column(CodingKeys.author)
        static let addedAt = Column(CodingKeys.addedAt)
        static let lastOpenedAt = Column(CodingKeys.lastOpenedAt)
    }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case recent, added, title, author, rating

    var id: String { rawValue }

    var label: String {
        switch self {
        case .recent: "Recently Opened"
        case .added: "Recently Added"
        case .title: "Title"
        case .author: "Author"
        case .rating: "Rating"
        }
    }
}

extension Array where Element == Book {
    func sorted(by sort: LibrarySort) -> [Book] {
        let byText = { (a: String, b: String) in a.localizedStandardCompare(b) == .orderedAscending }
        switch sort {
        case .recent:
            // Books never opened fall back to when they were added.
            return sorted { ($0.lastOpenedAt ?? $0.addedAt) > ($1.lastOpenedAt ?? $1.addedAt) }
        case .added:
            return sorted { $0.addedAt > $1.addedAt }
        case .title:
            return sorted { byText($0.title, $1.title) }
        case .author:
            return sorted { $0.author == $1.author ? byText($0.title, $1.title) : byText($0.author, $1.author) }
        case .rating:
            return sorted {
                let lhsRating = $0.personalRatingQuarterStars ?? 0
                let rhsRating = $1.personalRatingQuarterStars ?? 0
                return lhsRating == rhsRating ? byText($0.title, $1.title) : lhsRating > rhsRating
            }
        }
    }

    func matching(_ query: String) -> [Book] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return self }
        return filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }
}
