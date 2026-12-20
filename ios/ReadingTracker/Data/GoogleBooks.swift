import Foundation

protocol GoogleBooksEnriching: Sendable {
    func metadata(for book: Book) async throws -> GoogleBooksMetadata?
}

struct GoogleBooksMetadata: Sendable {
    var description: String?
    var pageCount: Int?
    var categories: [String]
    var language: String?
    var publisher: String? = nil
    var rating: CommunityRating? = nil
}

enum GoogleBooksApplyField: String, Identifiable, CaseIterable {
    case description, pageCount, language, publisher, tagsAndGenres
    var id: String { rawValue }
    var label: String {
        switch self {
        case .description: return "Description"
        case .pageCount: return "Page Count"
        case .language: return "Language"
        case .publisher: return "Publisher"
        case .tagsAndGenres: return "Tags & Genres"
        }
    }
}

struct GoogleBooksVolume: Identifiable, Sendable {
    let id: String
    let title: String
    let authors: [String]
    let publishedDate: String?
    let description: String?
    let pageCount: Int?
    let categories: [String]
    let mainCategory: String?
    let language: String?
    var publisher: String? = nil
    var rating: CommunityRating? = nil
    var coverURL: URL? = nil
    var isbns: [String] = []
}

/// Searches the Google Books API by ISBN first, then title and author.
/// No API key required at personal-app request volumes.
actor GoogleBooksClient: GoogleBooksEnriching {
    static let shared = GoogleBooksClient()
    private let session: URLSession
    private var lastRequestTime: Date = .distantPast

    init(session: URLSession = .shared) { self.session = session }

    private func throttle() async throws {
        let wait = 1.5 - Date().timeIntervalSince(lastRequestTime)
        if wait > 0 {
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        lastRequestTime = Date()
    }

    func metadata(for book: Book) async throws -> GoogleBooksMetadata? {
        if let isbn = OpenLibraryISBN.normalize(book.isbn) {
            if let result = try await search(query: "isbn:\(isbn)", exact: nil) { return result }
        }
        guard !book.title.isEmpty, !book.author.isEmpty else { return nil }
        let title = String(book.title.prefix(300))
        let author = String((book.author.components(separatedBy: ",").first ?? book.author).prefix(200))
        return try await search(
            query: "intitle:\(title) inauthor:\(author)",
            exact: (title: book.title, author: author)
        )
    }

    func search(title: String, author: String, isbn: String) async throws -> [GoogleBooksVolume] {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let normalizedISBN = OpenLibraryISBN.normalize(isbn) {
            let r = try await volumeList(query: "isbn:\(normalizedISBN)", maxResults: 5)
            if !r.isEmpty { return r }
        }
        guard !trimmedTitle.isEmpty else { return [] }
        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        var query = "intitle:\(String(trimmedTitle.prefix(100)))"
        if !trimmedAuthor.isEmpty {
            let first = String((trimmedAuthor.components(separatedBy: ",").first ?? trimmedAuthor).prefix(100))
            query += " inauthor:\(first)"
        }
        return try await volumeList(query: query, maxResults: 10)
    }

    /// Free-text catalog search for the More Results section.
    func search(query: String) async throws -> [GoogleBooksVolume] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let isbn = OpenLibraryISBN.normalize(trimmed) {
            return try await volumeList(query: "isbn:\(isbn)", maxResults: 10)
        }
        return try await volumeList(query: String(trimmed.prefix(200)), maxResults: 20)
    }

    private func volumeList(query: String, maxResults: Int) async throws -> [GoogleBooksVolume] {
        var components = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "maxResults", value: "\(maxResults)")
        ]
        if !Secrets.googleBooksAPIKey.isEmpty { queryItems.append(URLQueryItem(name: "key", value: Secrets.googleBooksAPIKey)) }
        components.queryItems = queryItems
        guard let url = components.url else { return [] }
        try Task.checkCancellation()
        try await throttle()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("ReadingTracker/0.1 (contact via GitHub)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return [] }
        guard http.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw URLError(.badServerResponse, userInfo: [
                NSLocalizedDescriptionKey: "Google Books HTTP \(http.statusCode): \(body.prefix(120))"
            ])
        }
        // Use JSONSerialization so type mismatches in individual fields never kill the whole array.
        let json = try JSONSerialization.jsonObject(with: data)
        guard let root = json as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let id = item["id"] as? String,
                  let info = item["volumeInfo"] as? [String: Any],
                  let title = info["title"] as? String else { return nil }
            let pageCountRaw = info["pageCount"]
            let pageCount = (pageCountRaw as? Int) ?? (pageCountRaw as? Double).map(Int.init) ?? nil
            return GoogleBooksVolume(
                id: id,
                title: title,
                authors: info["authors"] as? [String] ?? [],
                publishedDate: info["publishedDate"] as? String,
                description: BookDetailsText.description(info["description"] as? String),
                pageCount: pageCount.flatMap { $0 > 0 ? $0 : nil },
                categories: info["categories"] as? [String] ?? [],
                mainCategory: info["mainCategory"] as? String,
                language: info["language"] as? String,
                publisher: BookDetailsText.nonempty([info["publisher"] as? String ?? ""]).first,
                rating: Self.communityRating(average: info["averageRating"] as? Double,
                                             count: (info["ratingsCount"] as? Int) ?? (info["ratingsCount"] as? Double).map(Int.init)),
                coverURL: Self.coverURL(info),
                isbns: Self.isbns(info)
            )
        }
    }

    private func search(query: String, exact: (title: String, author: String)?) async throws -> GoogleBooksMetadata? {
        var components = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "maxResults", value: "5"),
            URLQueryItem(name: "fields", value: "items(volumeInfo(title,authors,description,pageCount,categories,language,publisher,averageRating,ratingsCount))")
        ]
        if !Secrets.googleBooksAPIKey.isEmpty { queryItems.append(URLQueryItem(name: "key", value: Secrets.googleBooksAPIKey)) }
        components.queryItems = queryItems
        guard let url = components.url else { return nil }
        try Task.checkCancellation()
        try await throttle()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("ReadingTracker/0.1 (contact via GitHub)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        guard let result = try? JSONDecoder().decode(GoogleBooksResponse.self, from: data),
              let items = result.items else { return nil }
        for item in items {
            let info = item.volumeInfo
            if let exact {
                guard Self.titleMatches(info.title, expected: exact.title) else { continue }
                if let authors = info.authors, !authors.isEmpty {
                    guard Self.authorOverlaps(authors, query: exact.author) else { continue }
                }
            }
            return GoogleBooksMetadata(
                description: BookDetailsText.description(info.description),
                pageCount: info.pageCount.flatMap { $0 > 0 ? $0 : nil },
                categories: info.categories ?? [],
                language: info.language,
                publisher: BookDetailsText.nonempty([info.publisher ?? ""]).first,
                rating: Self.communityRating(average: info.averageRating, count: info.ratingsCount)
            )
        }
        return nil
    }

    private static func coverURL(_ info: [String: Any]) -> URL? {
        guard let links = info["imageLinks"] as? [String: Any] else { return nil }
        for key in ["thumbnail", "smallThumbnail"] {
            if let raw = links[key] as? String,
               let url = URL(string: raw.replacingOccurrences(of: "http://", with: "https://")),
               url.scheme == "https" {
                return url
            }
        }
        return nil
    }

    private static func isbns(_ info: [String: Any]) -> [String] {
        let identifiers = info["industryIdentifiers"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        return identifiers.compactMap { entry in
            guard let type = entry["type"] as? String, type.hasPrefix("ISBN"),
                  let raw = entry["identifier"] as? String,
                  let isbn = OpenLibraryISBN.normalize(raw),
                  seen.insert(isbn).inserted else { return nil }
            return isbn
        }
    }

    private static func communityRating(average: Double?, count: Int?) -> CommunityRating? {
        guard let average, let count, count > 0, average > 0, average <= 5 else { return nil }
        return CommunityRating(average: average, count: count)
    }

    private static func titleMatches(_ returned: String?, expected: String) -> Bool {
        guard let returned else { return false }
        let r = matchText(returned)
        let e = matchText(expected)
        return r == e || r.contains(e) || e.contains(r)
    }

    private static func authorOverlaps(_ returned: [String], query: String) -> Bool {
        let queryWords = Set(matchText(query).components(separatedBy: " ").filter { $0.count > 2 })
        guard !queryWords.isEmpty else { return true }
        return returned.contains { author in
            let text = matchText(author)
            return queryWords.contains(where: text.contains)
        }
    }

    private static func matchText(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

private struct GoogleBooksResponse: Decodable {
    var items: [GoogleBooksItem]?
}
private struct GoogleBooksItem: Decodable {
    var id: String?
    var volumeInfo: GoogleBooksVolumeInfo
}
private struct GoogleBooksVolumeInfo: Decodable {
    var title: String?
    var authors: [String]?
    var description: String?
    var pageCount: Int?
    var categories: [String]?
    var language: String?
    var publisher: String?
    var publishedDate: String?
    var averageRating: Double?
    var ratingsCount: Int?
}
