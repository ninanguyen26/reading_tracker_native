import Foundation
import SwiftUI

enum LibraryFilter: Equatable {
    case all, status(ReadingStatus), wishlist

    var label: String {
        switch self {
        case .all: "All Books"
        case .status(let status): status.label
        case .wishlist: "Wishlist"
        }
    }
}

enum LibraryGenreFilter: Hashable {
    case all, genre(BookGenre), unclassified

    var label: String {
        switch self {
        case .all: "All Genres"
        case .genre(let genre): genre.displayName
        case .unclassified: "Unclassified"
        }
    }
}

/// State for the library screen: the book list, shelves, search, sort, and imports.
@MainActor
final class LibraryModel: ObservableObject {
    @Published private(set) var books: [Book] = []
    @Published private(set) var loaded = false
    @Published var query = "" { didSet { refreshSemanticSearch() } }
    @Published var filter: LibraryFilter = .all { didSet { refreshSemanticSearch() } }
    @Published var genreFilter: LibraryGenreFilter = .all { didSet { refreshSemanticSearch() } }
    /// Semantic ("Mood & Themes") matches for the current query, ranked by
    /// similarity, excluding books already under Title & Author.
    @Published private(set) var moodThemeBooks: [Book] = []
    private var embeddings: [String: [BookEmbedding.SegmentVector]] = [:]
    /// DEBUG score calibration: top semantic scores with winning segment.
    @Published private(set) var moodThemeDebug: [String] = []
    private var semanticTask: Task<Void, Never>?
    private var embeddingObservation: Task<Void, Never>?
    @Published var sort: LibrarySort {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: Self.sortKey) }
    }
    @Published private(set) var shelfList = ShelfList()
    @Published private var selectedShelfId: String? {
        didSet {
            UserDefaults.standard.set(selectedShelfId, forKey: Self.shelfKey)
            refreshSemanticSearch()
        }
    }
    @Published private(set) var importing: [String] = []
    @Published private(set) var wishlistSuggestions: [WishlistImportSuggestion] = []
    @Published private(set) var duplicateSuggestions: [DuplicateImportSuggestion] = []
    @Published var errorMessage: String?

    let environment: AppEnvironment
    private static let sortKey = "library-sort"
    private static let shelfKey = "library-shelf"
    private var observation: Task<Void, Never>?
    private var shelfObservation: Task<Void, Never>?

    init(environment: AppEnvironment) {
        self.environment = environment
        sort = UserDefaults.standard.string(forKey: Self.sortKey).flatMap(LibrarySort.init) ?? .recent
        selectedShelfId = UserDefaults.standard.string(forKey: Self.shelfKey)
        observation = Task { [weak self] in
            guard let database = self?.environment.database else { return }
            do {
                for try await books in database.observeBooks() {
                    self?.books = books
                    self?.loaded = true
                    self?.refreshSemanticSearch()
                }
            } catch {
                self?.errorMessage = "Your library couldn’t be loaded. \(error.localizedDescription)"
            }
        }
        shelfObservation = Task { [weak self] in
            guard let database = self?.environment.database else { return }
            do {
                for try await shelfList in database.observeShelves() { self?.shelfList = shelfList }
            } catch {
                self?.errorMessage = "Your shelves couldn’t be loaded. \(error.localizedDescription)"
            }
        }
        embeddingObservation = Task { [weak self] in
            guard let database = self?.environment.database else { return }
            do {
                for try await embeddings in database.observeBookEmbeddings() {
                    self?.embeddings = embeddings
                    self?.refreshSemanticSearch()
                }
            } catch {
                // Semantic search stays empty; title/author search unaffected.
            }
        }
        Task { [weak self] in await self?.environment.importer.recoverMissingCovers() }
    }

    deinit {
        observation?.cancel()
        shelfObservation?.cancel()
        embeddingObservation?.cancel()
        semanticTask?.cancel()
    }

    /// The chosen shelf; a remembered one that no longer exists counts as none.
    var activeShelf: Shelf? {
        shelfList.shelves.first { $0.id == selectedShelfId }
    }

    var booksOnActiveShelf: [Book] {
        shelfList.books(books, on: activeShelf?.id)
    }

    var readingStatusFilter: ReadingStatus? {
        if case .status(let status) = filter { return status }
        return nil
    }

    private var booksBeforeGenreFilter: [Book] {
        let books = booksOnActiveShelf.matching(query)
        return readingStatusFilter.map { status in books.filter { $0.readingStatus == status } } ?? books
    }

    var genreCounts: [LibraryGenreFilter: Int] {
        let books = booksBeforeGenreFilter
        var counts: [LibraryGenreFilter: Int] = [.all: books.count]
        for book in books {
            if book.genres.isEmpty {
                counts[.unclassified, default: 0] += 1
            }
            for genre in Set(book.genres) {
                counts[.genre(genre), default: 0] += 1
            }
        }
        return counts
    }

    /// Shelf + status + genre filters, before any search query. Both
    /// search sections draw from this set.
    private var filteredBooks: [Book] {
        let shelfBooks = booksOnActiveShelf
        let statusBooks = readingStatusFilter.map { status in
            shelfBooks.filter { $0.readingStatus == status }
        } ?? shelfBooks
        switch genreFilter {
        case .all: return statusBooks
        case .genre(let genre): return statusBooks.filter { $0.genres.contains(genre) }
        case .unclassified: return statusBooks.filter { $0.genres.isEmpty }
        }
    }

    /// Keyword section: substring title/author matches, in the chosen sort.
    var titleAuthorBooks: [Book] {
        filteredBooks.matching(query).sorted(by: sort)
    }

    var visibleBooks: [Book] {
        titleAuthorBooks + moodThemeBooks
    }

    /// Recomputes Mood & Themes for the current query, debounced. Semantic
    /// ranking ignores the sort menu — relevance is the order.
    private func refreshSemanticSearch() {
        semanticTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespaces)
        guard query.count >= BookEmbedding.minimumQueryLength else {
            moodThemeBooks = []
            moodThemeDebug = []
            return
        }
        let candidates = filteredBooks
        let embeddings = embeddings
        // Single-word queries also exact-match structured tags (moods,
        // genres, tags, warnings); those rank ahead of semantic hits.
        let titleIds = Set(candidates.matching(query).map(\.id))
        let exact = BookEmbedding.exactTagMatches(query: query, in: candidates)
            .filter { !titleIds.contains($0.id) }
            .sorted(by: sort)
        semanticTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            guard let queryVector = await SemanticEmbedder.shared.vector(for: query),
                  !Task.isCancelled else {
                self?.moodThemeBooks = exact
                return
            }
            // Debug scores include exact-tag books (marked [exact], with
            // rank) so semantic quality for tagged books stays measurable
            // instead of masked by the exact-tag guarantee.
            let scored = BookEmbedding.scored(
                queryVector: queryVector,
                candidates: candidates.compactMap { book in
                    embeddings[book.id].map { (book: book, vectors: $0) }
                },
                excluding: titleIds)
            let exactIds = Set(exact.map(\.id))
            var debug = scored.prefix(10).enumerated().map { index, entry in
                String(format: "#%d %.3f %@%@ — %@", index + 1, entry.score,
                       entry.segment,
                       exactIds.contains(entry.book.id) ? " [exact]" : "",
                       entry.book.title)
            }
            for (index, entry) in scored.enumerated()
            where index >= 10 && exactIds.contains(entry.book.id) {
                debug.append(String(format: "#%d %.3f %@ [exact] — %@",
                                    index + 1, entry.score, entry.segment,
                                    entry.book.title))
            }
            self?.moodThemeDebug = debug
            let semantic = scored.filter { !exactIds.contains($0.book.id) }
            let threshold = max(BookEmbedding.similarityFloor,
                                (semantic.first?.score ?? 0)
                                    * BookEmbedding.relativeCutoff)
            let ranked = semantic
                .filter { $0.score >= threshold }
                .prefix(BookEmbedding.maxResults)
                .map(\.book)
            self?.moodThemeBooks = exact + ranked.prefix(
                max(0, BookEmbedding.maxResults - exact.count))
        }
    }

    func select(_ shelf: Shelf?) {
        selectedShelfId = shelf?.id
    }

    /// Creates a shelf. With no books (the shelf bar) it opens the new shelf; otherwise it adds them to it.
    func createShelf(named name: String, adding books: [Book] = []) {
        runShelfChange { database in
            guard let shelf = try await database.createShelf(named: name, adding: books.map(\.id)) else { return }
            if books.isEmpty {
                self.select(shelf)
            }
        }
    }

    func rename(_ shelf: Shelf, to name: String) {
        runShelfChange { try await $0.renameShelf(id: shelf.id, to: name) }
    }

    func delete(_ shelf: Shelf) {
        if selectedShelfId == shelf.id { select(nil) }
        runShelfChange { try await $0.deleteShelf(id: shelf.id) }
    }

    func toggle(_ book: Book, on shelf: Shelf) {
        let onShelf = !shelfList.isBook(book.id, on: shelf.id)
        runShelfChange { try await $0.setBook(id: book.id, onShelf: shelf.id, onShelf) }
    }

    func add(_ books: [Book], to shelf: Shelf) {
        runShelfChange { try await $0.setBooks(ids: books.map(\.id), onShelf: shelf.id, true) }
    }

    func remove(_ books: [Book], from shelf: Shelf) {
        runShelfChange { try await $0.setBooks(ids: books.map(\.id), onShelf: shelf.id, false) }
    }

    func setReadingStatus(_ status: ReadingStatus, for books: [Book], onFinished: @escaping (Book) -> Void) {
        Task {
            do {
                if let saved = try await environment.database.setReadingStatus(status, for: books.map(\.id)) {
                    onFinished(saved)
                }
            } catch {
                errorMessage = "Reading status couldn’t be updated. \(error.localizedDescription)"
            }
        }
    }

    private func runShelfChange(_ change: @escaping (AppDatabase) async throws -> Void) {
        Task {
            do {
                try await change(environment.database)
            } catch {
                errorMessage = "Your shelves couldn’t be updated. \(error.localizedDescription)"
            }
        }
    }

    func coverURL(for book: Book) -> URL? {
        book.coverFileName.map(environment.storage.url(for:))
    }

    func importPhysicalBook(isbn: String) {
        Task {
            do {
                try await environment.importer.importPhysicalBook(isbn: isbn) { [weak self] suggestion in
                    self?.duplicateSuggestions.append(suggestion)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func importFiles(_ urls: [URL]) {
        Task {
            var failures: [String] = []
            for url in urls {
                importing.append(url.lastPathComponent)
                defer { importing.removeAll { $0 == url.lastPathComponent } }
                do {
                    try await environment.importer.importBook(from: url) { [weak self] suggestion in
                        self?.wishlistSuggestions.append(suggestion)
                    } onDuplicateDetected: { [weak self] suggestion in
                        self?.duplicateSuggestions.append(suggestion)
                    }
                } catch {
                    failures.append(error.localizedDescription)
                }
                // Files from "Open in…" are copied into an Inbox folder; we have our own copy now.
                if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
            }
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        }
    }

    func resolveWishlistSuggestion(_ suggestion: WishlistImportSuggestion, savedBookID: Int?) async throws {
        try await environment.importer.resolveWishlistSuggestion(suggestion, savedBookID: savedBookID)
        wishlistSuggestions.removeAll { $0.id == suggestion.id }
    }

    func resolveDuplicateSuggestion(_ suggestion: DuplicateImportSuggestion, merge: Bool) async throws {
        try await environment.importer.resolveDuplicateSuggestion(suggestion, merge: merge)
        duplicateSuggestions.removeAll { $0.id == suggestion.id }
    }

    func delete(_ book: Book) {
        delete([book])
    }

    func delete(_ books: [Book]) {
        Task {
            var failures: [String] = []
            for book in books {
                do {
                    try await environment.importer.delete(book)
                } catch {
                    failures.append("“\(book.title)” couldn’t be deleted. \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
        }
    }
}
