import Foundation

struct DiscoveryBook: Codable, Identifiable, Sendable {
    let id: Int
    let title: String
    let author: String
    var description: String?
    var coverURL: URL?
    let alternateCoverURLs: [URL]?
    var isbns: [String]
    let language: String?
    var rating: Double? = nil
    var ratingsCount: Int? = nil
    var pageCount: Int? = nil
    var publisher: String? = nil
    var categories: [String]? = nil
    var googleRating: Double? = nil
    var googleRatingsCount: Int? = nil
    var releaseYear: Int? = nil
    var subtitle: String? = nil

    /// Count-weighted average across sources, like Book Details.
    var communityRating: (average: Double, count: Int)? {
        let parts: [(Double, Int)] = [
            (rating, ratingsCount),
            (googleRating, googleRatingsCount)
        ].compactMap { average, count in
            guard let average, let count, count > 0, average > 0 else { return nil }
            return (average, count)
        }
        let total = parts.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return nil }
        return (parts.reduce(0) { $0 + $1.0 * Double($1.1) } / Double(total), total)
    }

    var coverSources: [URL] {
        let hardcover = ([coverURL].compactMap { $0 } + (alternateCoverURLs ?? [])).filter { url in
            url.scheme == "https" &&
                (url.host?.hasSuffix(".hardcover.app") == true ||
                 url.host?.hasSuffix(".google.com") == true ||
                 url.host?.hasSuffix(".googleusercontent.com") == true) &&
                url.user == nil && url.password == nil && url.port == nil
        }
        let openLibrary = isbns.compactMap { rawISBN -> URL? in
            guard let isbn = OpenLibraryISBN.normalize(rawISBN) else { return nil }
            return URL(string: "https://covers.openlibrary.org/b/isbn/\(isbn)-M.jpg?default=false")
        }
        var seen = Set<URL>()
        return (hardcover + openLibrary).filter { seen.insert($0).inserted }
    }

    var sourceURL: URL { URL(string: "https://hardcover.app/books/\(id)")! }

    func matchesISBN(_ key: String) -> Bool {
        isbns.contains { OpenLibraryISBN.equivalenceKey($0) == key }
    }

    func libraryMatch(in books: [Book]) -> Book? {
        if let matched = books.first(where: { $0.hardcoverBookID == id }) { return matched }
        if let matched = books.first(where: { book in
            guard book.hardcoverBookID == nil, let isbn = OpenLibraryISBN.equivalenceKey(book.isbn) else { return false }
            return matchesISBN(isbn)
        }) { return matched }
        let title = BookTitle.normalizedMainTitle(title)
        let author = BookTitle.normalized(author)
        guard !title.isEmpty, !author.isEmpty else { return nil }
        return books.first {
            BookTitle.normalizedMainTitle($0.title) == title &&
            BookTitle.normalized($0.author) == author
        }
    }
}

struct WishlistImportSuggestion: Identifiable {
    let book: Book
    let candidates: [DiscoveryBook]
    let metadata: HardcoverMetadata?

    var id: String { book.id }

    static func candidates(for book: Book, in wishlist: [DiscoveryBook], suggestedBookID: Int?) -> [DiscoveryBook] {
        let isbn = OpenLibraryISBN.equivalenceKey(book.isbn)
        let title = normalized(book.title)
        let author = normalized(book.author)
        let hasTitleAndAuthor = !title.isEmpty && !author.isEmpty
        return wishlist.filter { saved in
            saved.id == suggestedBookID ||
                isbn.map { saved.matchesISBN($0) } == true ||
                (hasTitleAndAuthor && normalized(saved.title) == title && normalized(saved.author) == author)
        }
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

struct DiscoverySeriesEntry: Codable, Identifiable, Sendable {
    let book: DiscoveryBook
    let position: Double?
    var id: Int { book.id }
}

struct DiscoverySeries: Codable, Identifiable, Sendable {
    let id: Int
    let name: String
    let currentPosition: Double?
    let entries: [DiscoverySeriesEntry]
    let nextOffset: Int?
}

struct DiscoverySeriesPage: Codable, Sendable {
    let entries: [DiscoverySeriesEntry]
    let nextOffset: Int?
}

struct BookDiscovery: Codable, Sendable {
    let bookID: Int
    let series: [DiscoverySeries]
    let authorBooks: [DiscoveryBook]
    let similarBooks: [DiscoveryBook]?
}

struct DiscoveryPreviewMetadata: Codable, Sendable {
    let description: String?
    let genres: [String]
    let moods: [String]
    let releaseYear: Int?
    let rating: Double?
    let ratingsCount: Int?
    let language: String?
    var publisher: String? = nil
    var pages: Int? = nil
}

struct CatalogRecommendationPage: Decodable, Sendable {
    let candidates: [RecommendationCandidate]
    let nextOffset: Int?
}

struct CatalogTasteProfile: Decodable, Sendable {
    let moods: [String]
    let genres: [String]
    let hasSimilarBooks: Bool
}

/// Persistent cache for discovery responses (series, more-by-author, similar,
/// previews). These lists change slowly and are identical on every open of the
/// same book, so they are served from disk instantly and refreshed in the
/// background once stale. Stored in Caches, so the system may purge it under
/// storage pressure; a purge just means the next open refetches.
actor DiscoveryCache {
    static let shared = DiscoveryCache()

    struct Entry: Codable {
        var storedAt: Date
        /// JSON-encoded value; nil records a known miss (negative cache).
        var payload: Data?
    }

    private var entries: [String: Entry]?
    private let maxEntries = 300

    private var fileURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("discovery-cache.json")
    }

    private func load() -> [String: Entry] {
        if let entries { return entries }
        var loaded: [String: Entry] = [:]
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            loaded = decoded
        }
        entries = loaded
        return loaded
    }

    func entry(for key: String) -> Entry? { load()[key] }

    func store(_ payload: Data?, for key: String) {
        var all = load()
        all[key] = Entry(storedAt: Date(), payload: payload)
        if all.count > maxEntries {
            for old in all.sorted(by: { $0.value.storedAt < $1.value.storedAt })
                .prefix(all.count - maxEntries) {
                all.removeValue(forKey: old.key)
            }
        }
        entries = all
        if let fileURL, let data = try? JSONEncoder().encode(all) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

enum BookDiscoveryClient {
    private struct MoodRequest: Encodable { let mood: BookMood; let offset: Int; let seeds: [RecommendationSeed]? }
    private struct PicksRequest: Encodable { let moods: [BookMood]; let genres: [String]; let offset: Int; let seeds: [RecommendationSeed]? }
    private struct TasteRequest: Encodable { let seeds: [RecommendationSeed] }
    private struct BookID: Encodable { let bookID: Int; var language: String? = nil }
    private struct Lookup: Encodable { let isbn: String?; let title: String; let author: String; var language: String? = nil }
    private struct Page: Encodable { let seriesID: Int; let offset: Int; var bookID: Int? = nil; var language: String? = nil }
    private struct Response: Decodable { let discovery: BookDiscovery? }
    private struct PreviewResponse: Decodable { let preview: DiscoveryPreviewMetadata? }

    static func language(for book: Book) -> String? {
        book.languages.lazy.compactMap(BookDetailsText.languageCode).first
    }

    // Discovery lists (series, more-by-author, similar) change slowly, so a
    // week-old copy is fine to show while a refresh runs. Known misses are
    // remembered briefly so unmatched books don't refetch on every open.
    private static let discoveryTTL: TimeInterval = 7 * 24 * 60 * 60
    private static let missTTL: TimeInterval = 60 * 60
    private static let previewTTL: TimeInterval = 24 * 60 * 60

    private static func discoveryKey(bookID: Int, language: String?) -> String {
        "discovery:\(bookID):\(language ?? "")"
    }

    private static func discoveryKey(for book: Book, language: String?) -> String {
        if let bookID = book.hardcoverBookID, bookID > 0 {
            return discoveryKey(bookID: bookID, language: language)
        }
        if let isbn = OpenLibraryISBN.normalize(book.isbn) {
            return "discovery:isbn:\(isbn):\(language ?? "")"
        }
        return "discovery:title:\(book.title.lowercased())|\(book.author.lowercased()):\(language ?? "")"
    }

    /// Cached discovery for instant display, however old; nil if never fetched
    /// or known to have no match.
    static func cachedDiscovery(for book: Book) async -> BookDiscovery? {
        await cachedDiscovery(key: discoveryKey(for: book, language: language(for: book)))
    }

    static func cachedDiscovery(bookID: Int, language: String?) async -> BookDiscovery? {
        await cachedDiscovery(key: discoveryKey(bookID: bookID, language: language))
    }

    private static func cachedDiscovery(key: String) async -> BookDiscovery? {
        guard let payload = await DiscoveryCache.shared.entry(for: key)?.payload else { return nil }
        return try? JSONDecoder().decode(BookDiscovery.self, from: payload)
    }

    private static func isFresh(_ entry: DiscoveryCache.Entry, ttl: TimeInterval) -> Bool {
        Date().timeIntervalSince(entry.storedAt) < (entry.payload == nil ? missTTL : ttl)
    }

    static func discover(for book: Book) async throws -> BookDiscovery? {
        let language = language(for: book)
        let key = discoveryKey(for: book, language: language)
        if let entry = await DiscoveryCache.shared.entry(for: key), isFresh(entry, ttl: discoveryTTL) {
            return await cachedDiscovery(key: key)
        }
        do {
            let result = try await fetchDiscovery(for: book, language: language)
            await storeDiscovery(result, key: key, language: language)
            return result
        } catch {
            if let stale = await cachedDiscovery(key: key) { return stale }
            throw error
        }
    }

    private static func fetchDiscovery(for book: Book, language: String?) async throws -> BookDiscovery? {
        if let bookID = book.hardcoverBookID, bookID > 0 {
            if let discovery = try await fetchDiscovery(bookID: bookID, language: language) { return discovery }
        }
        let isbn = OpenLibraryISBN.normalize(book.isbn)
        guard isbn != nil || (!book.title.isEmpty && !book.author.isEmpty) else { return nil }
        let lookup = Lookup(isbn: isbn, title: String(book.title.prefix(500)), author: String(book.author.prefix(300)))
        var localizedLookup = lookup
        localizedLookup.language = language
        let result: Response = try await request(
            "discovery", body: localizedLookup, legacyBody: language == nil ? nil : lookup
        )
        return result.discovery
    }

    static func discover(bookID: Int, language: String?) async throws -> BookDiscovery? {
        let key = discoveryKey(bookID: bookID, language: language)
        if let entry = await DiscoveryCache.shared.entry(for: key), isFresh(entry, ttl: discoveryTTL) {
            return await cachedDiscovery(key: key)
        }
        do {
            let result = try await fetchDiscovery(bookID: bookID, language: language)
            await storeDiscovery(result, key: key, language: language)
            return result
        } catch {
            if let stale = await cachedDiscovery(key: key) { return stale }
            throw error
        }
    }

    private static func fetchDiscovery(bookID: Int, language: String?) async throws -> BookDiscovery? {
        let result: Response = try await request(
            "discovery", body: BookID(bookID: bookID, language: language),
            legacyBody: language == nil ? nil : BookID(bookID: bookID)
        )
        return result.discovery
    }

    private static func storeDiscovery(_ result: BookDiscovery?, key: String, language: String?) async {
        let payload = result.flatMap { try? JSONEncoder().encode($0) }
        await DiscoveryCache.shared.store(payload, for: key)
        // Also file it under the resolved Hardcover ID so the catalog path
        // (tapping a related book) hits the same entry.
        if let result {
            let idKey = discoveryKey(bookID: result.bookID, language: language)
            if idKey != key { await DiscoveryCache.shared.store(payload, for: idKey) }
        }
    }

    static func seriesPage(id: Int, offset: Int, currentBookID: Int?, language: String?) async throws -> DiscoverySeriesPage {
        let key = "series:\(id):\(offset):\(currentBookID ?? 0):\(language ?? "")"
        if let entry = await DiscoveryCache.shared.entry(for: key), isFresh(entry, ttl: discoveryTTL),
           let payload = entry.payload,
           let page = try? JSONDecoder().decode(DiscoverySeriesPage.self, from: payload) {
            return page
        }
        do {
            let page: DiscoverySeriesPage = try await request(
                "series", body: Page(seriesID: id, offset: offset, bookID: currentBookID, language: language),
                legacyBody: Page(seriesID: id, offset: offset)
            )
            await DiscoveryCache.shared.store(try? JSONEncoder().encode(page), for: key)
            return page
        } catch {
            if let payload = await DiscoveryCache.shared.entry(for: key)?.payload,
               let page = try? JSONDecoder().decode(DiscoverySeriesPage.self, from: payload) {
                return page
            }
            throw error
        }
    }

    static func preview(for bookID: Int) async throws -> DiscoveryPreviewMetadata? {
        let key = "preview:\(bookID)"
        if let entry = await DiscoveryCache.shared.entry(for: key), isFresh(entry, ttl: previewTTL) {
            guard let payload = entry.payload else { return nil }
            return try? JSONDecoder().decode(DiscoveryPreviewMetadata.self, from: payload)
        }
        do {
            let response: PreviewResponse = try await request("preview", body: BookID(bookID: bookID), legacyBody: nil)
            let payload = response.preview.flatMap { try? JSONEncoder().encode($0) }
            await DiscoveryCache.shared.store(payload, for: key)
            return response.preview
        } catch {
            if let payload = await DiscoveryCache.shared.entry(for: key)?.payload {
                return try? JSONDecoder().decode(DiscoveryPreviewMetadata.self, from: payload)
            }
            throw error
        }
    }

    static func books(for mood: BookMood, offset: Int, seeds: [RecommendationSeed]) async throws -> CatalogRecommendationPage {
        try await request("mood-books", body: MoodRequest(mood: mood, offset: offset, seeds: seeds),
                          legacyBody: MoodRequest(mood: mood, offset: offset, seeds: nil))
    }

    static func discoverPicks(moods: [BookMood], genres: [String], offset: Int,
                              seeds: [RecommendationSeed]) async throws -> CatalogRecommendationPage {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-discover-page-fixtures") {
            let candidates = (0..<12).map { index in
                let id = 900_000 + offset + index
                let book = DiscoveryBook(id: id, title: "Catalog Book \(id)", author: "Author \(id)",
                                         description: "A story from the test catalog.", coverURL: nil,
                                         alternateCoverURLs: nil, isbns: [], language: "en")
                return RecommendationCandidate(book: book, genres: [], moods: [])
            }
            return CatalogRecommendationPage(candidates: candidates, nextOffset: offset < 72 ? offset + 36 : nil)
        }
        #endif
        return try await request("discover-picks", body: PicksRequest(moods: moods, genres: genres, offset: offset, seeds: seeds),
                                 legacyBody: PicksRequest(moods: moods, genres: genres, offset: offset, seeds: nil))
    }

    static func search(query: String) async throws -> [DiscoveryBook] {
        struct SearchRequest: Encodable { let query: String }
        struct SearchResponse: Decodable { let results: [DiscoveryBook] }
        let response: SearchResponse = try await request(
            "search", body: SearchRequest(query: query), legacyBody: nil)
        return response.results
    }

    static func tasteProfile(seeds: [RecommendationSeed]) async throws -> CatalogTasteProfile {
        try await request("taste-profile", body: TasteRequest(seeds: seeds), legacyBody: nil)
    }

    private static func request<Body: Encodable, Result: Decodable>(
        _ path: String, body: Body, legacyBody: Body?
    ) async throws -> Result {
        guard let base = HardcoverClient.configuredEndpoint?.deletingLastPathComponent() else {
            throw HardcoverError.notConfigured
        }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        // Every catalog path (discovery, series, preview, mood-books,
        // discover-picks, search, taste-profile) goes through here, so a
        // connected user's token is attached in exactly one place.
        request = try await HardcoverAccount.shared.authorize(request)
        let usedUserToken = request.value(forHTTPHeaderField: "Authorization") != nil
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401, usedUserToken {
            await HardcoverAccount.shared.handleUnauthorized()
            throw HardcoverError.hardcoverAuth
        }
        if status == 400, let legacyBody {
            return try await self.request(path, body: legacyBody, legacyBody: nil)
        }
        guard status == 200 else { throw HardcoverError.unavailable }
        return try JSONDecoder().decode(Result.self, from: data)
    }
}
