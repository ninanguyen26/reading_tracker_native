import Foundation

protocol GoogleBooksEnriching: Sendable {
    func metadata(for book: Book) async throws -> GoogleBooksMetadata?
}

struct GoogleBooksMetadata: Sendable {
    var description: String?
    var pageCount: Int?
    var categories: [String]
    var language: String?
}

/// Searches the Google Books API by ISBN first, then title and author.
/// No API key required at personal-app request volumes.
actor GoogleBooksClient: GoogleBooksEnriching {
    static let shared = GoogleBooksClient()
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func metadata(for book: Book) async throws -> GoogleBooksMetadata? {
        if let isbn = OpenLibraryISBN.normalize(book.isbn) {
            if let result = try await search(query: "isbn:\(isbn)", exact: nil) { return result }
        }
        guard !book.title.isEmpty, book.author != "Unknown author" else { return nil }
        let title = String(book.title.prefix(300))
        let author = String((book.author.components(separatedBy: ",").first ?? book.author).prefix(200))
        return try await search(
            query: "intitle:\(title) inauthor:\(author)",
            exact: (title: book.title, author: author)
        )
    }

    private func search(query: String, exact: (title: String, author: String)?) async throws -> GoogleBooksMetadata? {
        var components = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "maxResults", value: "5"),
            URLQueryItem(name: "fields", value: "items(volumeInfo(title,authors,description,pageCount,categories,language))")
        ]
        guard let url = components.url else { return nil }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 20)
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
                language: info.language
            )
        }
        return nil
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
    var volumeInfo: GoogleBooksVolumeInfo
}
private struct GoogleBooksVolumeInfo: Decodable {
    var title: String?
    var authors: [String]?
    var description: String?
    var pageCount: Int?
    var categories: [String]?
    var language: String?
}
