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

/// Advanced Books filters. Empty/nil fields don't constrain; set fields
/// combine with AND, and with the status/genre/shelf filters.
struct AdvancedFilter: Equatable {
    enum PageRange: String, CaseIterable, Hashable {
        case under300, from300To400, from400To500, over500
        var label: String {
            switch self {
            case .under300: "Under 300"
            case .from300To400: "300–400"
            case .from400To500: "400–500"
            case .over500: "500+"
            }
        }
        func contains(_ pages: Int) -> Bool {
            switch self {
            case .under300: pages < 300
            case .from300To400: (300..<400).contains(pages)
            case .from400To500: (400...500).contains(pages)
            case .over500: pages > 500
            }
        }
    }

    var finishedYears: Set<Int> = []
    /// Minimum personal rating in quarter-stars (16 = 4 stars).
    var minRatingQuarterStars: Int?
    var unratedOnly = false
    var pageRanges: Set<PageRange> = []
    var formats: Set<BookFormat> = []
    var minCommunityRating: Double?
    var tags: Set<String> = []

    var isActive: Bool { self != AdvancedFilter() }

    /// Number of constrained fields, for the filter button badge.
    var activeCount: Int {
        [finishedYears.isEmpty, minRatingQuarterStars == nil && !unratedOnly,
         pageRanges.isEmpty, formats.isEmpty,
         minCommunityRating == nil, tags.isEmpty].filter { !$0 }.count
    }

    func matches(_ book: Book) -> Bool {
        if !finishedYears.isEmpty {
            guard let finished = book.finishedReadingAt,
                  finishedYears.contains(Calendar.current.component(.year, from: finished))
            else { return false }
        }
        if unratedOnly {
            guard book.personalRatingQuarterStars == nil else { return false }
        } else if let minRatingQuarterStars {
            guard let rating = book.personalRatingQuarterStars,
                  rating >= minRatingQuarterStars else { return false }
        }
        if !pageRanges.isEmpty {
            guard let pages = book.pageCount,
                  pageRanges.contains(where: { $0.contains(pages) }) else { return false }
        }
        if !formats.isEmpty && !formats.contains(book.format) { return false }
        if let minCommunityRating {
            guard let rating = book.communityRating?.average,
                  rating >= minCommunityRating else { return false }
        }
        if !tags.isEmpty && tags.isDisjoint(with: book.tags) { return false }
        return true
    }
}

/// State for the library screen: the book list, shelves, search, sort, and imports.
@MainActor
final class LibraryModel: ObservableObject {
    @Published private(set) var books: [Book] = []
    @Published private(set) var loaded = false
    @Published var query = "" {
        didSet {
            if query != submittedQuery { clearExternalSearch() }
            refreshSemanticSearch()
            scheduleExternalSearch()
        }
    }
    /// External catalog results ("More Results"), fetched after a typing
    /// pause or on submit.
    @Published private(set) var moreResults: [DiscoveryBook] = []
    @Published private(set) var searchingExternal = false
    @Published private(set) var externalSearchFailed = false
    private(set) var submittedQuery: String?
    private var externalTask: Task<Void, Never>?
    private var externalDebounceTask: Task<Void, Never>?
    @Published var filter: LibraryFilter = .all { didSet { refreshSemanticSearch() } }
    @Published var genreFilter: LibraryGenreFilter = .all { didSet { refreshSemanticSearch() } }
    @Published var advancedFilter = AdvancedFilter() { didSet { refreshSemanticSearch() } }
    /// Semantic ("Mood & Themes") matches for the current query, ranked by
    /// similarity, excluding books already under Title & Author.
    @Published private(set) var moodThemeBooks: [Book] = []
    private var embeddings: [String: [BookEmbedding.SegmentVector]] = [:]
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
    /// Set by the Continue Reading widget's deep link; LibraryView consumes it.
    @Published var pendingContinueBookId: String?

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
                    if let self {
                        await WidgetSnapshotWriter.update(books: books, database: self.environment.database) {
                            self.coverURL(for: $0)
                        }
                    }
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
        let genreBooks: [Book]
        switch genreFilter {
        case .all: genreBooks = statusBooks
        case .genre(let genre): genreBooks = statusBooks.filter { $0.genres.contains(genre) }
        case .unclassified: genreBooks = statusBooks.filter { $0.genres.isEmpty }
        }
        return advancedFilter.isActive
            ? genreBooks.filter { advancedFilter.matches($0) } : genreBooks
    }

    /// Keyword section: substring title/author matches, in the chosen sort.
    var titleAuthorBooks: [Book] {
        filteredBooks.matching(query).sorted(by: sort)
    }

    /// Advanced-filter options with counts, from the whole library so
    /// options don't vanish as other filters narrow the list.
    var finishedYearCounts: [(year: Int, count: Int)] {
        var counts: [Int: Int] = [:]
        for book in books {
            if let finished = book.finishedReadingAt {
                counts[Calendar.current.component(.year, from: finished), default: 0] += 1
            }
        }
        return counts.sorted { $0.key > $1.key }.map { (year: $0.key, count: $0.value) }
    }

    var tagCounts: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for book in books {
            for tag in Set(book.tags) { counts[tag, default: 0] += 1 }
        }
        return counts.sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .map { (tag: $0.key, count: $0.value) }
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
            let scored = BookEmbedding.scored(
                queryVector: queryVector,
                candidates: candidates.compactMap { book in
                    embeddings[book.id].map { (book: book, vectors: $0) }
                },
                excluding: titleIds)
            let exactIds = Set(exact.map(\.id))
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

    /// Debounced external search: fires after a 600ms typing pause.
    private func scheduleExternalSearch() {
        externalDebounceTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, query != submittedQuery else { return }
        externalDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self, self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
            self.submitExternalSearch()
        }
    }

    /// Searches the external catalogs now (submit, or typing pause).
    func submitExternalSearch() {
        externalDebounceTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else { return }
        submittedQuery = self.query
        externalTask?.cancel()
        searchingExternal = true
        externalSearchFailed = false
        moreResults = []
        externalTask = Task { [weak self] in
            async let hardcover = Self.result { try await BookDiscoveryClient.search(query: query) }
            async let google = Self.result { try await GoogleBooksClient.shared.search(query: query) }
            let (hardcoverResult, googleResult) = await (hardcover, google)
            guard !Task.isCancelled, let self, self.submittedQuery == self.query else { return }
            let hardcoverBooks = (try? hardcoverResult.get()) ?? []
            let googleBooks = ((try? googleResult.get()) ?? []).map(Self.discoveryBook(from:))
            self.moreResults = Self.merged(hardcover: hardcoverBooks, google: googleBooks)
            self.externalSearchFailed = hardcoverBooks.isEmpty && googleBooks.isEmpty &&
                (Self.isFailure(hardcoverResult) || Self.isFailure(googleResult))
            self.searchingExternal = false
        }
    }

    private func clearExternalSearch() {
        guard submittedQuery != nil else { return }
        submittedQuery = nil
        externalTask?.cancel()
        searchingExternal = false
        externalSearchFailed = false
        moreResults = []
    }

    private static func isFailure<T>(_ result: Result<T, Error>) -> Bool {
        if case .failure = result { return true }
        return false
    }

    private static func result<T>(_ work: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private static func discoveryBook(from volume: GoogleBooksVolume) -> DiscoveryBook {
        // Negative IDs mark Google-only books; Hardcover IDs are positive.
        var hash: UInt64 = 14695981039346656037
        for byte in volume.id.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return DiscoveryBook(
            id: -Int(hash % 1_000_000_000) - 1,
            title: volume.title,
            author: volume.authors.joined(separator: ", "),
            description: volume.description,
            coverURL: volume.coverURL,
            alternateCoverURLs: nil,
            isbns: volume.isbns,
            language: volume.language,
            pageCount: volume.pageCount,
            publisher: volume.publisher,
            categories: volume.categories,
            googleRating: volume.rating?.average,
            googleRatingsCount: volume.rating?.count,
            releaseYear: volume.publishedDate.flatMap { Int($0.prefix(4)) })
    }

    /// One row per book across both sources, editions included:
    /// first occurrence wins identity, later ones fill gaps.
    private static func merged(hardcover: [DiscoveryBook], google: [DiscoveryBook]) -> [DiscoveryBook] {
        var results: [DiscoveryBook] = []
        for candidate in hardcover + google {
            if let index = results.firstIndex(where: { sameBook($0, candidate) }) {
                var book = results[index]
                if book.rating == nil { book.rating = candidate.rating; book.ratingsCount = candidate.ratingsCount }
                if book.googleRating == nil {
                    book.googleRating = candidate.googleRating
                    book.googleRatingsCount = candidate.googleRatingsCount
                }
                if book.subtitle == nil { book.subtitle = candidate.subtitle }
                if book.releaseYear == nil { book.releaseYear = candidate.releaseYear }
                if book.coverURL == nil { book.coverURL = candidate.coverURL }
                if book.description == nil { book.description = candidate.description }
                if book.pageCount == nil { book.pageCount = candidate.pageCount }
                if book.publisher == nil { book.publisher = candidate.publisher }
                if book.categories == nil { book.categories = candidate.categories }
                for isbn in candidate.isbns where !book.isbns.contains(isbn) { book.isbns.append(isbn) }
                results[index] = book
            } else {
                results.append(candidate)
            }
        }
        return results
    }

    private static func sameBook(_ a: DiscoveryBook, _ b: DiscoveryBook) -> Bool {
        let aISBNs = Set(a.isbns.compactMap { OpenLibraryISBN.equivalenceKey($0) })
        if !aISBNs.isEmpty, b.isbns.contains(where: {
            OpenLibraryISBN.equivalenceKey($0).map(aISBNs.contains) == true
        }) { return true }
        return normalizedTitle(a.title) == normalizedTitle(b.title) &&
            !normalized(a.author).isEmpty &&
            normalized(a.author) == normalized(b.author)
    }

    /// Subtitle-insensitive: "The Great Alone" == "The Great Alone: A Novel".
    private static func normalizedTitle(_ text: String) -> String {
        normalized(String(text.prefix { $0 != ":" }))
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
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
