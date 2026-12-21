import CryptoKit
import Foundation
import PDFKit
import ReadiumShared
import UIKit

struct DuplicateImportSuggestion: Identifiable, Sendable {
    let importedBook: Book
    let existingBook: Book
    var id: String { importedBook.id }
}

enum ImportError: LocalizedError, Equatable {
    case unsupportedFile(String)
    case copyFailed(String)
    case wishlistMatchUnavailable
    case physicalBookNotFound

    var errorDescription: String? {
        switch self {
        case .unsupportedFile(let name): "\u{201C}\(name)\u{201D} isn\u{2019}t an EPUB or PDF file."
        case .copyFailed(let name): "\u{201C}\(name)\u{201D} couldn\u{2019}t be copied into your library."
        case .wishlistMatchUnavailable: "This Wishlist match is no longer available."
        case .physicalBookNotFound: "No book was found for this barcode. Try importing an ebook file instead."
        }
    }
}

/// Adds book files to the library: copies the file in, reads its title,
/// author and cover, preserves optional embedded metadata, and saves it to the database.
@MainActor
final class BookImporter {
    private let database: AppDatabase
    private let storage: BookStorage
    private let readium: ReadiumServices
    private let openLibrary: (any OpenLibraryEnriching)?
    private let hardcover: (any HardcoverEnriching)?
    private let googleBooks: (any GoogleBooksEnriching)?
    private let isbnLab: (any ISBNLabEnriching)?
    private let classifier: BookGenreClassifier?
    private var enrichments: [String: Task<Void, Never>] = [:]
    private var pageTasks: [String: Task<Void, Never>] = [:]
    private var checkingPublicationYears: Set<String> = []
    private var backfillingHardcoverReadingMetadata = false
    private var backfillingCommunityRatings = false

    static let coverSize = CGSize(width: 600, height: 900)

    init(database: AppDatabase, storage: BookStorage, readium: ReadiumServices = .shared,
         openLibrary: (any OpenLibraryEnriching)? = OpenLibraryClient.shared,
         classifier: BookGenreClassifier? = .shared,
         hardcover: (any HardcoverEnriching)? = HardcoverClient.shared,
         googleBooks: (any GoogleBooksEnriching)? = GoogleBooksClient.shared,
         isbnLab: (any ISBNLabEnriching)? = ISBNLabClient.shared) {
        self.database = database
        self.storage = storage
        self.readium = readium
        self.openLibrary = openLibrary
        self.classifier = classifier
        self.hardcover = hardcover
        self.googleBooks = googleBooks
        self.isbnLab = isbnLab
    }

    /// Imports a file from anywhere: the Files picker, "Open in…", or the app bundle.
    @discardableResult
    func importBook(from source: URL, onWishlistSuggestion: ((WishlistImportSuggestion) -> Void)? = nil,
                    onDuplicateDetected: ((DuplicateImportSuggestion) -> Void)? = nil) async throws -> Book {
        // Files from the picker or other apps are only readable inside this scope.
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let name = source.lastPathComponent
        guard let format = Self.detectFormat(of: source) else { throw ImportError.unsupportedFile(name) }

        let id = UUID().uuidString
        let fileName = "\(id).\(format.fileExtension)"
        let destination = storage.url(for: fileName)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
        } catch {
            throw ImportError.copyFailed(name)
        }
        let fileHash = Self.sha256(at: destination)

        var coverFileName: String?
        do {
            let publication = try await readium.openPublication(at: destination)
            let metadata = publication.metadata
            let pdfMetadata = format == .pdf ? PDFBookMetadata(url: destination) : nil
            let isbn: String?
            switch format {
            case .epub: isbn = await Self.epubISBN(in: publication)
            case .pdf: isbn = pdfMetadata?.isbn ?? OpenLibraryISBN.normalize(metadata.identifier)
            case .physical, .none: isbn = nil
            }
            let cover = format == .pdf
                ? Self.renderPDFCover(at: destination)
                : try? await publication.coverFitting(maxSize: Self.coverSize).get()
            if let data = cover?.jpegData(compressionQuality: 0.85) {
                coverFileName = "\(id)-cover.jpg"
                try data.write(to: storage.url(for: coverFileName!))
            }
            let initialPages = format == .pdf
                ? PDFDocument(url: destination).map { BookPageCount(count: $0.pageCount, source: .pdf) }
                : BookPageCounter.embedded(publication)
            var book = Book(
                id: id,
                title: Self.clean(metadata.title) ?? Self.title(fromFileName: name),
                author: Self.joinedAuthors(metadata.authors.map(\.name)),
                format: format,
                fileName: fileName,
                coverFileName: coverFileName,
                description: BookDetailsText.description(pdfMetadata?.description ?? Self.clean(metadata.description)),
                series: format == .epub ? (metadata.belongsTo["series"] ?? []).compactMap {
                    guard let name = Self.clean($0.name) else { return nil }
                    return BookSeries(name: name, position: $0.position)
                } : pdfMetadata?.series ?? [],
                subjects: pdfMetadata?.subjects ?? metadata.subjects.compactMap { Self.clean($0.name) },
                languages: pdfMetadata?.languages ?? metadata.languages.compactMap { Self.clean($0) },
                isbn: isbn,
                publisher: pdfMetadata?.publisher ?? Self.joinedPublishers(metadata.publishers.map(\.name)),
                embeddedEditionYear: format == .epub ? Self.editionYear(from: metadata.published) : pdfMetadata?.editionYear,
                didReadEmbeddedEditionYear: true,
                pageCount: initialPages?.count,
                pageCountSource: initialPages?.source,
                size: Self.fileSize(of: destination),
                addedAt: Date(),
                lastOpenedAt: nil,
                locator: nil,
                progression: 0
            )
            (book.title, book.subtitle) = BookTitle.split(book.title)
            book.fileHash = fileHash
            let (imported, duplicate) = try await database.insertImportedBook(book)
            if let duplicate, let onDuplicateDetected {
                onDuplicateDetected(DuplicateImportSuggestion(importedBook: imported, existingBook: duplicate))
            }
            Task { await updatePageCount(for: imported, publication: publication) }
            enrichAfterImport(imported, onWishlistSuggestion: onWishlistSuggestion)
            return imported
        } catch {
            // Don't leave half-imported files behind.
            try? FileManager.default.removeItem(at: destination)
            if let coverFileName { try? FileManager.default.removeItem(at: storage.url(for: coverFileName)) }
            throw error
        }
    }

    func delete(_ book: Book) async throws {
        enrichments.removeValue(forKey: book.id)?.cancel()
        pageTasks.removeValue(forKey: book.id)?.cancel()
        try await database.deleteBook(id: book.id)
        storage.removeFiles(of: book)
    }

    /// Save the imported file immediately; network failures never fail an import.
    private func enrichAfterImport(_ book: Book, onWishlistSuggestion: ((WishlistImportSuggestion) -> Void)?) {
        let classifier = classifier
        let openLibrary = openLibrary
        enrichments[book.id] = Task { [weak self] in
            defer { self?.enrichments[book.id] = nil }
            guard let database = self?.database else { return }
            // Clear embedded subjects can be classified immediately, without AI or network.
            if let decision = SubjectGenreMapping.classify(book.subjects), classifier != nil {
                try? await database.saveAutomaticGenre(id: book.id, decision: decision,
                                                       inputSignature: GenreInput(book: book).signature)
            }
            if let openLibrary {
                do {
                    if let metadata = try await openLibrary.metadata(for: book) {
                        try Task.checkCancellation()
                        _ = try await database.enrichBook(id: book.id, metadata: metadata,
                            fields: Set(OpenLibraryField.allCases), classify: false, preferLongerDescription: true)
                        let rating = try? await openLibrary.rating(workKey: metadata.workKey)
                        try? await database.saveOpenLibraryRating(id: book.id, workKey: metadata.workKey,
                                                                  rating: rating ?? nil)
                    }
                } catch { /* Keep the local import even if lookup fails. */ }
            }
            guard !Task.isCancelled else { return }
            await updateCatalogPages(id: book.id)
            await self?.updateHardcover(for: book, onWishlistSuggestion: onWishlistSuggestion)
            await self?.updateISBNLab(for: book.id)
            // Always run after enrichment (or its failure), including fully embedded imports.
            await classifier?.classifyBook(id: book.id, database: database)
            await self?.updateGoogleBooks(for: book.id)
            try? await database.markCommunityRatingsChecked(id: book.id)
        }
    }

    func waitForMetadata(bookID: String) async { await enrichments[bookID]?.value }

    func resolveDuplicateSuggestion(_ suggestion: DuplicateImportSuggestion, merge: Bool) async throws {
        if merge {
            enrichments.removeValue(forKey: suggestion.importedBook.id)?.cancel()
            pageTasks.removeValue(forKey: suggestion.importedBook.id)?.cancel()
            try await database.mergeImportedDuplicate(imported: suggestion.importedBook, into: suggestion.existingBook)
            if !suggestion.existingBook.fileName.isEmpty {
                try? FileManager.default.removeItem(at: storage.url(for: suggestion.existingBook.fileName))
            }
            if let oldCover = suggestion.existingBook.coverFileName,
               oldCover != suggestion.importedBook.coverFileName {
                try? FileManager.default.removeItem(at: storage.url(for: oldCover))
            }
        }
    }

    func resolveWishlistSuggestion(_ suggestion: WishlistImportSuggestion, savedBookID: Int?) async throws {
        let bookID = suggestion.id
        if let savedBookID {
            guard suggestion.candidates.contains(where: { $0.id == savedBookID }),
                  try await database.mergeWishlistBook(savedBookID, into: bookID, metadata: suggestion.metadata) else {
                throw ImportError.wishlistMatchUnavailable
            }
        } else if let metadata = suggestion.metadata {
            try await database.enrichHardcover(id: bookID, metadata: metadata)
        }
        Task { await classifier?.classifyBook(id: bookID, database: database) }
    }

    /// Revisit an existing book when its details are opened, without rescanning the library.
    func updatePublicationYears(id: String) async {
        guard checkingPublicationYears.insert(id).inserted else { return }
        defer { checkingPublicationYears.remove(id) }
        await waitForMetadata(bookID: id)
        await updateCatalogPages(id: id)
        guard !Task.isCancelled, let book = try? await database.book(id: id),
              book.hardcoverPublicationYears?.release == nil else { return }

        if !book.didReadEmbeddedEditionYear {
            do {
                let url = storage.url(for: book.fileName)
                switch book.format {
                case .epub:
                    let metadata = try await readium.openPublication(at: url).metadata
                    try Task.checkCancellation()
                    try await database.saveEmbeddedPublicationYear(id: id, year: Self.editionYear(from: metadata.published),
                        isbn: OpenLibraryISBN.normalize(metadata.identifier))
                case .pdf:
                    if FileManager.default.isReadableFile(atPath: url.path) {
                        try await database.saveEmbeddedPublicationYear(id: id, year: PDFBookMetadata(url: url).editionYear)
                    }
                case .physical, .none:
                    break
                }
            } catch { /* The catalog may still know the year if the file could not be read. */ }
        }

        guard let hardcover, !Task.isCancelled, let latest = try? await database.book(id: id),
              latest.hardcoverPublicationYears == nil else { return }
        do {
            let metadata = try await hardcover.metadata(for: latest)
            try Task.checkCancellation()
            // A matched record from an older backend has no year fields. Retry after it is updated.
            if let years = metadata == nil ? HardcoverPublicationYears() : metadata?.publicationYears {
                try await database.saveHardcoverPublicationYears(id: id, isbn: latest.isbn, bookID: metadata?.bookID, years: years)
            }
        } catch { /* Retry on a later visit after a network failure. */ }
    }

    func backfillHardcoverReadingMetadata() async {
        guard let hardcover, !backfillingHardcoverReadingMetadata else { return }
        backfillingHardcoverReadingMetadata = true
        defer { backfillingHardcoverReadingMetadata = false }
        do {
            let books = try await database.booksMissingHardcoverReadingMetadata()
            for book in books where enrichments[book.id] == nil {
                try Task.checkCancellation()
                // One book's failure must not stop the rest of the backfill.
                do {
                    let metadata = try await hardcover.metadata(for: book)
                    try Task.checkCancellation()
                    try await database.saveHardcoverReadingMetadata(id: book.id, metadata: metadata)
                } catch is CancellationError { throw CancellationError() }
                catch HardcoverError.rateLimited {
                    // Stop; remaining books retry next launch.
                    return
                } catch { continue }
                // Hardcover free plan: 60 requests/min. Pace under it.
                try await Task.sleep(nanoseconds: 1_200_000_000)
            }
        } catch { /* Resume remaining lookups next launch after an interruption. */ }
    }

    /// Fill/refresh Open Library and Google Books community ratings, a batch
    /// per launch so a large library doesn't hammer either API.
    func backfillCommunityRatings() async {
        guard !backfillingCommunityRatings else { return }
        backfillingCommunityRatings = true
        defer { backfillingCommunityRatings = false }
        guard let books = try? await database.booksNeedingCommunityRatings(limit: 50) else { return }
        for book in books where enrichments[book.id] == nil {
            if Task.isCancelled { return }
            if let openLibrary, let workKey = book.openLibraryWorkKey {
                let rating = try? await openLibrary.rating(workKey: workKey)
                try? await database.saveOpenLibraryRating(id: book.id, workKey: workKey, rating: rating ?? nil)
            }
            if let googleBooks, let metadata = try? await googleBooks.metadata(for: book) {
                try? await database.saveGoogleBooksRating(id: book.id, rating: metadata.rating)
            }
            try? await database.markCommunityRatingsChecked(id: book.id)
        }
    }

    /// Revisit old unclassified books using their saved evidence and fill missing Hardcover tags.
    func retryUnclassifiedGenres() async throws -> Bool {
        guard let classifier else { return true }
        var lookupAvailable = true
        let candidates = try await database.allBooks().filter(\.isAutomaticallyUnclassified)
        let withTags = candidates.filter { !$0.hardcoverGenres.isEmpty }
        let withoutTags = candidates.filter { $0.hardcoverGenres.isEmpty }
        for candidate in withTags + withoutTags {
            try Task.checkCancellation()
            guard var book = try await database.book(id: candidate.id), book.isAutomaticallyUnclassified else { continue }
            if book.hardcoverGenres.isEmpty, let hardcover, lookupAvailable {
                let metadata: HardcoverMetadata?
                do {
                    metadata = try await hardcover.metadata(for: book)
                } catch {
                    try Task.checkCancellation()
                    lookupAvailable = false
                    metadata = nil
                }
                if let metadata {
                    try Task.checkCancellation()
                    try await database.saveMissingHardcoverGenreTags(id: book.id, metadata: metadata)
                    guard let updated = try await database.book(id: book.id), updated.isAutomaticallyUnclassified else { continue }
                    book = updated
                }
            }
            let input = GenreInput(book: book)
            if let decision = await classifier.classify(input) {
                try Task.checkCancellation()
                try await database.saveAutomaticGenre(id: book.id, decision: decision, inputSignature: input.signature,
                                                      onlyIfUnclassified: true)
            }
        }
        return lookupAvailable
    }

    func updatePageCount(for book: Book, publication: Publication? = nil) async {
        if let task = pageTasks[book.id] { await task.value; return }
        if book.pageCountSource == .pdf || book.pageCountSource == .embedded { return }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { pageTasks[book.id] = nil }
            if book.pageCountSource == nil {
                do {
                    let url = storage.url(for: book.fileName)
                    let pub: Publication
                    if let publication { pub = publication } else { pub = try await readium.openPublication(at: url) }
                    if book.isbn == nil, let isbn = OpenLibraryISBN.normalize(pub.metadata.identifier) {
                        try await database.saveEmbeddedISBN(id: book.id, isbn: isbn)
                    }
                    if let count = try await BookPageCounter.measure(publication: pub, format: book.format, url: url) {
                        try Task.checkCancellation()
                        try await database.savePageCount(id: book.id, measurement: count)
                    }
                } catch { /* Keep a known count; never invent one from an unreadable file. */ }
            }
            if enrichments[book.id] == nil { await updateCatalogPages(id: book.id) }
        }
        pageTasks[book.id] = task
        await task.value
    }

    private func updateCatalogPages(id: String) async {
        guard let openLibrary, !Task.isCancelled,
              let book = try? await database.book(id: id), book.format == .epub || book.format.isFileless,
              book.pageCountSource == nil || book.pageCountSource == .estimated || book.pageCountSource == .hardcover,
              let count = try? await openLibrary.exactEditionPages(for: book), !Task.isCancelled else { return }
        try? await database.savePageCount(id: id, measurement: count)
    }

    /// Optional account-backed fallback. Never blocks saving or reading an import.
    private func updateHardcover(for imported: Book, onWishlistSuggestion: ((WishlistImportSuggestion) -> Void)?) async {
        guard !Task.isCancelled, let book = try? await database.book(id: imported.id) else { return }
        let wishlist = imported.hardcoverBookID == nil ? (try? await database.wishlistBooks()) ?? [] : []
        var metadata: HardcoverMetadata?
        var verifiedISBNMatch = false
        var lookupCompleted = false
        do {
            if let hardcover {
                // This request has no title or author fallback. Only the file's own ISBN can verify a match.
                if !wishlist.isEmpty, let isbn = imported.isbn, OpenLibraryISBN.equivalenceKey(isbn) != nil {
                    metadata = try await hardcover.metadata(matchingISBN: isbn)
                    verifiedISBNMatch = metadata != nil
                }
                if metadata == nil { metadata = try await hardcover.metadata(for: book) }
                lookupCompleted = true
            }
        } catch { /* Local title and author matches are still available offline. */ }
        guard !Task.isCancelled else { return }

        do {
            if verifiedISBNMatch, let metadata, wishlist.contains(where: { $0.id == metadata.bookID }),
               try await database.mergeWishlistBook(metadata.bookID, into: book.id, metadata: metadata) {
                return
            }
            if !verifiedISBNMatch, let onWishlistSuggestion {
                let candidates = WishlistImportSuggestion.candidates(for: imported, in: wishlist,
                                                                     suggestedBookID: metadata?.bookID)
                if !candidates.isEmpty {
                    onWishlistSuggestion(WishlistImportSuggestion(book: book, candidates: candidates, metadata: metadata))
                    return
                }
            }
            if let metadata {
                try await database.enrichHardcover(id: book.id, metadata: metadata)
            } else if lookupCompleted {
                try await database.saveHardcoverReadingMetadata(id: book.id, metadata: nil, recordNoMatch: true)
            }
        } catch { /* Authentication, offline and catalog failures leave the local book usable. */ }
    }

    /// Fetches subjects from ISBNLab when the book has an ISBN and subjects are still empty.
    private func updateISBNLab(for id: String) async {
        guard let isbnLab, !Task.isCancelled,
              let book = try? await database.book(id: id),
              let isbn = OpenLibraryISBN.normalize(book.isbn),
              book.subjects.isEmpty else { return }
        guard let metadata = try? await isbnLab.metadata(isbn: isbn) else { return }
        guard !Task.isCancelled else { return }
        let subjects = BookDetailsText.nonempty(metadata.subjects + metadata.genres)
        guard !subjects.isEmpty else { return }
        try? await database.enrichISBNLabSubjects(id: id, subjects: subjects)
    }

    /// Maps Google Books categories to genres + tags; fills description and pages when still missing.
    /// Runs after the classifier so genre mapping is a last-resort fallback for unclassified books.
    private func updateGoogleBooks(for id: String) async {
        guard let googleBooks, !Task.isCancelled,
              let book = try? await database.book(id: id) else { return }
        guard let metadata = try? await googleBooks.metadata(for: book) else { return }
        guard !Task.isCancelled else { return }
        let (genreDecision, tags) = SubjectGenreMapping.classifyGoogleBooks(metadata.categories)
        try? await database.enrichGoogleBooks(id: id, metadata: metadata, tags: tags)
        // Re-run classifier: Google Books may have filled a description the classifier never saw.
        await classifier?.classifyBook(id: id, database: database)
        // Apply category-mapped genres as a last resort if classifier still found nothing.
        if let decision = genreDecision,
           let latest = try? await database.book(id: id), latest.isAutomaticallyUnclassified {
            try? await database.saveAutomaticGenre(id: id, decision: decision,
                                                   inputSignature: GenreInput(book: latest).signature)
        }
    }

    func importPhysicalBook(isbn: String, onDuplicateDetected: ((DuplicateImportSuggestion) -> Void)? = nil) async throws -> Book {
        let normalizedISBN = OpenLibraryISBN.normalize(isbn) ?? isbn

        var title: String?
        var author: String?

        if let info = await Self.openLibraryBookInfo(isbn: normalizedISBN) {
            title = info.title
            if !info.author.isEmpty { author = info.author }
        }

        if title == nil, let info = await Self.googleBooksInfo(isbn: normalizedISBN) {
            title = info.title
            if author == nil, !info.author.isEmpty { author = info.author }
        }

        guard let title, !title.isEmpty else { throw ImportError.physicalBookNotFound }

        let id = UUID().uuidString
        let coverFileName = await Self.downloadCover(isbn: normalizedISBN, id: id, storage: storage)
        var book = Book(
            id: id,
            title: title,
            author: author ?? "",
            format: .physical,
            fileName: "",
            coverFileName: coverFileName,
            isbn: normalizedISBN,
            size: 0,
            addedAt: Date(),
            lastOpenedAt: nil,
            locator: nil,
            progression: 0
        )
        (book.title, book.subtitle) = BookTitle.split(book.title)
        book.didReadEmbeddedEditionYear = true

        let (imported, duplicate) = try await database.insertImportedBook(book)
        if let duplicate, let onDuplicateDetected {
            onDuplicateDetected(DuplicateImportSuggestion(importedBook: imported, existingBook: duplicate))
        }
        enrichAfterImport(imported, onWishlistSuggestion: nil)
        return imported
    }

    /// Adds a catalog book (search/discovery preview) to the library. It
    /// behaves like a physical book: no file, stopwatch sessions, page
    /// progress. Returns the existing book instead of duplicating it.
    func addCatalogBook(_ catalog: DiscoveryBook) async throws -> Book {
        if let existing = catalog.libraryMatch(in: try await database.allBooks()) {
            return existing
        }
        let id = UUID().uuidString
        var coverFileName: String?
        if let coverURL = catalog.coverSources.first {
            coverFileName = await Self.downloadCover(url: coverURL, id: id, storage: storage)
        }
        if coverFileName == nil, let isbn = catalog.isbns.first {
            coverFileName = await Self.downloadCover(isbn: isbn, id: id, storage: storage)
        }
        var book = Book(
            id: id,
            title: catalog.title,
            author: catalog.author,
            format: .none,
            fileName: "",
            coverFileName: coverFileName,
            isbn: catalog.isbns.first,
            size: 0,
            addedAt: Date(),
            lastOpenedAt: nil,
            locator: nil,
            progression: 0
        )
        (book.title, book.subtitle) = BookTitle.split(catalog.title)
        if book.subtitle == nil { book.subtitle = catalog.subtitle }
        book.description = catalog.description
        book.publisher = catalog.publisher
        book.subjects = catalog.categories ?? []
        if let language = catalog.language { book.languages = [language] }
        if let pageCount = catalog.pageCount, pageCount > 0 { book.pageCount = pageCount }
        if catalog.id > 0 {
            book.hardcoverBookID = catalog.id
            book.hardcoverRating = catalog.rating
            book.hardcoverRatingsCount = catalog.ratingsCount
        }
        book.googleBooksRating = catalog.googleRating
        book.googleBooksRatingsCount = catalog.googleRatingsCount
        book.didReadEmbeddedEditionYear = true
        let (imported, _) = try await database.insertImportedBook(book)
        enrichAfterImport(imported, onWishlistSuggestion: nil)
        return imported
    }

    func recoverMissingCovers() async {
        guard let books = try? await database.allBooks() else { return }
        for book in books {
            guard let coverFileName = book.coverFileName,
                  let isbn = book.isbn,
                  !FileManager.default.fileExists(atPath: storage.url(for: coverFileName).path) else { continue }
            guard let newFileName = await Self.downloadCover(isbn: isbn, id: book.id, storage: storage) else { continue }
            try? await database.setCoverFileName(id: book.id, coverFileName: newFileName)
        }
    }

    // MARK: Helpers

    private static func epubISBN(in publication: Publication) async -> String? {
        if let primary = OpenLibraryISBN.normalize(publication.metadata.identifier),
           OpenLibraryISBN.equivalenceKey(primary) != nil { return primary }

        // Readium exposes the primary identifier, which may be a UUID. The package can also list an ISBN.
        let containerNamespace = "urn:oasis:names:tc:opendocument:xmlns:container"
        let opfNamespace = "http://www.idpf.org/2007/opf"
        guard let container = await epubXML(in: publication, at: "META-INF/container.xml"),
              let rootfile = container.nodes(namespace: containerNamespace, name: "rootfile").first,
              let packagePath = rootfile.attributes[BookMetadataXML.key("", "full-path")],
              let package = await epubXML(in: publication, at: packagePath),
              let metadata = package.nodes(namespace: opfNamespace, name: "metadata").first else { return nil }
        return OpenLibraryISBN.uniqueISBN(in: metadata.values(namespace: BookMetadataXML.dc, name: "identifier"))
    }

    private static func epubXML(in publication: Publication, at path: String) async -> BookMetadataXML.Node? {
        guard let href = RelativeURL(string: path), let resource = publication.get(href),
              let data = await resource.read(range: 0..<2_000_001).getOrNil(),
              data.count <= 2_000_000 else { return nil }
        return BookMetadataXML.parse(data)
    }

    private static func editionYear(from date: Date?) -> Int? {
        guard let date else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let year = calendar.component(.year, from: date)
        return calendar.component(.era, from: date) == 1 && (1...9999).contains(year) ? year : nil
    }

    /// Works out the format from the file's first bytes, falling back to its extension.
    nonisolated static func detectFormat(of url: URL) -> BookFormat? {
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 4)) ?? Data()
            if head.starts(with: [0x25, 0x50, 0x44, 0x46]) { return .pdf }  // %PDF
            if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return .epub } // PK.. (zip)
        }
        return BookFormat(rawValue: url.pathExtension.lowercased())
    }

    /// "my_great-book.epub" -> "my great book"
    nonisolated static func title(fromFileName name: String) -> String {
        let base = name
            .replacingOccurrences(of: "\\.[^.]*$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[_-]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? "Untitled" : base
    }

    nonisolated static func joinedAuthors(_ names: [String]) -> String {
        var seen = Set<String>()
        let authors = names.flatMap { $0.split(separator: ";", omittingEmptySubsequences: false) }
            .compactMap { name -> String? in
                guard let cleaned = clean(String(name)) else { return nil }
                let comparisonKey = cleaned
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                    .lowercased(with: Locale(identifier: "en_US_POSIX"))
                return seen.insert(comparisonKey).inserted ? cleaned : nil
            }
        return authors.joined(separator: ", ")
    }

    nonisolated static func joinedPublishers(_ names: [String]) -> String? {
        let publishers = BookDetailsText.nonempty(names)
        return publishers.isEmpty ? nil : publishers.joined(separator: ", ")
    }

    private nonisolated static func clean(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func fileSize(of url: URL) -> Int64 {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
        return size?.int64Value ?? 0
    }

    private nonisolated static func sha256(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The first page of a PDF, as a cover image.
    private static func renderPDFCover(at url: URL) -> UIImage? {
        guard let page = PDFDocument(url: url)?.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let scale = coverSize.width / max(bounds.width, 1)
        return page.thumbnail(of: CGSize(width: bounds.width * scale, height: bounds.height * scale), for: .mediaBox)
    }

    private nonisolated static func downloadCover(url: URL, id: String, storage: BookStorage) async -> String? {
        guard url.scheme == "https",
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              data.count > 1000 else { return nil }
        let fileName = "\(id)-cover.jpg"
        try? data.write(to: storage.url(for: fileName))
        return fileName
    }

    private nonisolated static func downloadCover(isbn: String, id: String, storage: BookStorage) async -> String? {
        guard let url = URL(string: "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              data.count > 1000 else { return nil }  // tiny response = no cover placeholder
        let fileName = "\(id)-cover.jpg"
        try? data.write(to: storage.url(for: fileName))
        return fileName
    }

    private nonisolated static func openLibraryBookInfo(isbn: String) async -> (title: String, author: String)? {
        struct EditionResponse: Decodable {
            struct WorkRef: Decodable { var key: String }
            var title: String?
            var works: [WorkRef]?
        }
        struct WorkResponse: Decodable {
            struct AuthorEntry: Decodable {
                struct AuthorRef: Decodable { var key: String }
                var author: AuthorRef
            }
            var authors: [AuthorEntry]?
        }
        struct AuthorResponse: Decodable { var name: String? }

        guard let url = URL(string: "https://openlibrary.org/isbn/\(isbn).json"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let edition = try? JSONDecoder().decode(EditionResponse.self, from: data),
              let title = edition.title, !title.isEmpty else { return nil }

        var authorName = ""
        if let workKey = edition.works?.first?.key,
           let workURL = URL(string: "https://openlibrary.org\(workKey).json"),
           let (workData, workResp) = try? await URLSession.shared.data(from: workURL),
           (workResp as? HTTPURLResponse)?.statusCode == 200,
           let work = try? JSONDecoder().decode(WorkResponse.self, from: workData),
           let authorKey = work.authors?.first?.author.key,
           let authorURL = URL(string: "https://openlibrary.org\(authorKey).json"),
           let (authorData, authorResp) = try? await URLSession.shared.data(from: authorURL),
           (authorResp as? HTTPURLResponse)?.statusCode == 200,
           let authorRecord = try? JSONDecoder().decode(AuthorResponse.self, from: authorData),
           let name = authorRecord.name {
            authorName = name
        }

        return (title, authorName)
    }

    private nonisolated static func googleBooksInfo(isbn: String) async -> (title: String, author: String)? {
        struct Response: Decodable {
            struct Item: Decodable {
                struct VolumeInfo: Decodable {
                    var title: String?
                    var authors: [String]?
                }
                var volumeInfo: VolumeInfo
            }
            var items: [Item]?
        }

        guard let url = URL(string: "https://www.googleapis.com/books/v1/volumes?q=isbn:\(isbn)"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let response = try? JSONDecoder().decode(Response.self, from: data),
              let item = response.items?.first,
              let title = item.volumeInfo.title, !title.isEmpty else { return nil }

        let author = item.volumeInfo.authors?.joined(separator: ", ") ?? ""
        return (title, author)
    }
}
