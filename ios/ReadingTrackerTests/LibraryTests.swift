import ReadiumShared
import GRDB
import XCTest
@testable import ReadingTracker

@MainActor
final class LibraryTests: XCTestCase {
    func testDiscoverHomeShelfCapsAtTenBooks() {
        XCTAssertEqual(HomeRecommendations.count, 10)
    }

    private var database: AppDatabase!
    private var storage: BookStorage!
    private var importer: BookImporter!

    override func setUp() async throws {
        database = try AppDatabase.inMemory()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        storage = BookStorage(directory: folder)
        importer = BookImporter(database: database, storage: storage, openLibrary: nil, classifier: nil)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: storage.directory)
    }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext), "Missing fixture \(name).\(ext)")
    }

    private func filesInStorage() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: storage.directory.path).sorted()
    }

    func testWishlistPersistsCatalogBooksWithoutCreatingLibraryBooks() async throws {
        let book = DiscoveryBook(
            id: 42, title: "A Catalog Book", author: "Avery Quinn", description: "A new story.",
            coverURL: URL(string: "https://images.hardcover.app/cover.jpg"), alternateCoverURLs: nil,
            isbns: ["9780140328721"], language: "en"
        )
        let diskDatabase = try AppDatabase.onDisk(directory: storage.directory)
        let initiallySaved = try await diskDatabase.isWishlisted(book.id)
        XCTAssertFalse(initiallySaved)
        try await diskDatabase.setWishlisted(book, saved: true)
        try await diskDatabase.setWishlisted(book, saved: true)

        let reopened = try AppDatabase.onDisk(directory: storage.directory)
        let isSaved = try await reopened.isWishlisted(book.id)
        XCTAssertTrue(isSaved)
        var wishlist = reopened.observeWishlist().makeAsyncIterator()
        let savedBooks = try await wishlist.next()
        XCTAssertEqual(savedBooks?.map(\.id), [book.id])
        XCTAssertEqual(savedBooks?.first?.title, book.title)
        XCTAssertEqual(savedBooks?.first?.coverSources, book.coverSources)
        let libraryBooks = try await reopened.allBooks()
        XCTAssertTrue(libraryBooks.isEmpty)

        try await reopened.setWishlisted(book, saved: false)
        let remaining = try await wishlist.next()
        XCTAssertEqual(remaining?.count, 0)
        let isStillSaved = try await reopened.isWishlisted(book.id)
        XCTAssertFalse(isStillSaved)
    }

    private func discoverCatalog() throws -> [RecommendationCandidate] {
        try JSONDecoder().decode([RecommendationCandidate].self, from: Data(contentsOf: fixture("DiscoverCatalog", "json")))
    }

    func testDiscoverUsesPersonalRatingsAndExcludesKnownBooks() throws {
        let catalog = try discoverCatalog()
        let piranesi = try XCTUnwrap(catalog.first { $0.book.title == "Piranesi" })
        let dune = try XCTUnwrap(catalog.first { $0.book.title == "Dune" })
        let beachRead = try XCTUnwrap(catalog.first { $0.book.title == "Beach Read" })
        let favorite = Book(id: "favorite", title: "Favorite Space Novel", author: "Avery Quinn", format: .epub,
                            fileName: "favorite.epub", genres: [.scienceFiction], size: 0, addedAt: .now,
                            progression: 1, personalRatingQuarterStars: 20)
        let owned = Book(id: "owned", title: "Dune", author: "Frank Herbert", format: .epub,
                         fileName: "owned.epub", size: 0, addedAt: .now, progression: 0)
        let ranked = HomeRecommendations.ranked(candidates: catalog, library: [favorite, owned], wishlist: [piranesi.book],
                                                feedback: [beachRead.id: .alreadyRead])
        XCTAssertGreaterThanOrEqual(ranked.count, HomeRecommendations.count)
        XCTAssertEqual(Set(ranked.map(\.id)).count, ranked.count)
        XCTAssertFalse(ranked.contains { [piranesi.id, dune.id, beachRead.id].contains($0.id) })
        XCTAssertTrue(try XCTUnwrap(ranked.first).candidate.genres.contains("Science Fiction"))
        XCTAssertNil(try XCTUnwrap(ranked.first).reason)
        let remaining = HomeRecommendations.ranked(candidates: catalog, library: [favorite, owned], wishlist: [piranesi.book], feedback: [:])
            .filter { $0.id != beachRead.id }
        XCTAssertEqual(ranked.map(\.id).first, remaining.map(\.id).first)
    }

    func testDiscoverExplainsSpecificConnectionsToBooksTheReaderLiked() throws {
        let circe = try XCTUnwrap(discoverCatalog().first { $0.book.title == "Circe" })
        let mythology = Book(id: "mythology", title: "Mythology Favorite", author: "Avery Quinn", format: .epub,
                             fileName: "favorite.epub", subjects: ["Greek mythology"], size: 0, addedAt: .now,
                             progression: 1, personalRatingQuarterStars: 20)
        let reason = HomeRecommendations.ranked(candidates: [circe], library: [mythology], wishlist: [], feedback: [:])
            .first?.reason
        XCTAssertEqual(reason, "Like “Mythology Favorite”, this book draws on Greek mythology.")
    }

    func testDiscoverUsesReadingHistoryWhenBooksAreUnrated() throws {
        let catalog = try discoverCatalog()
        let dune = try XCTUnwrap(catalog.first { $0.book.title == "Dune" })
        let circe = try XCTUnwrap(catalog.first { $0.book.title == "Circe" })
        var mythology = Book(id: "mythology", title: "Mythology Book", author: "Avery Quinn", format: .epub,
                             fileName: "mythology.epub", subjects: ["Greek mythology"], size: 0, addedAt: .now,
                             progression: 0, readingStatus: .reading)
        let unread = Book(id: "space", title: "Space Book", author: "Frank Herbert", format: .epub,
                          fileName: "space.epub", genres: [.scienceFiction], size: 0, addedAt: .now, progression: 0)
        func picks(_ library: [Book]) -> [HomeRecommendation] {
            HomeRecommendations.ranked(candidates: [dune, circe], library: library, wishlist: [], feedback: [:])
        }

        XCTAssertEqual(picks([mythology, unread]).first?.id, dune.id)
        XCTAssertNil(picks([mythology, unread]).first?.reason)

        mythology.progression = 0.1
        XCTAssertEqual(picks([mythology, unread]).first?.id, circe.id)
        XCTAssertEqual(picks([mythology, unread]).first?.reason,
                       "This book draws on Greek mythology, like “Mythology Book”, which you’re reading.")

        mythology.readingStatus = .finished
        XCTAssertEqual(picks([mythology, unread]).first?.reason,
                       "This book draws on Greek mythology, like “Mythology Book”, which you finished.")

        mythology.personalRatingQuarterStars = 4
        XCTAssertEqual(picks([mythology, unread]).first?.id, dune.id)
        XCTAssertNil(picks([mythology, unread]).last?.reason)

        mythology.readingStatus = .dnf
        XCTAssertEqual(picks([mythology]).last?.id, circe.id)
        mythology.personalRatingQuarterStars = nil
        XCTAssertEqual(picks([mythology]).map(\.id), picks([]).map(\.id))
    }

    func testMoodPicksPersonalizeTheSameCatalogPage() throws {
        let candidates = try JSONDecoder().decode(CatalogRecommendationPage.self, from: Data("""
            {"candidates":[
              {"book":{"id":101,"title":"Comic Mystery","author":"A. Quinn","isbns":[]},"genres":["Mystery"],"moods":["Funny"]},
              {"book":{"id":102,"title":"Comic Memoir","author":"J. Lee","isbns":[]},"genres":["Memoir"],"moods":["Funny"]}
            ],"nextOffset":48}
            """.utf8)).candidates
        var favorite = Book(id: "favorite", title: "Favorite", author: "Reader", format: .epub,
                            fileName: "favorite.epub", hardcoverMoods: ["reflective"], genres: [.mystery],
                            size: 0, addedAt: .now, progression: 1, readingStatus: .finished)
        XCTAssertEqual(HomeRecommendations.orderedMoods(library: [favorite]).first, .reflective)
        XCTAssertEqual(HomeRecommendations.ranked(candidates: candidates, library: [favorite], wishlist: [],
                                                   feedback: [:]).first?.id, 101)
        favorite.genres = [.memoir]
        XCTAssertEqual(HomeRecommendations.ranked(candidates: candidates, library: [favorite], wishlist: [],
                                                   feedback: [:]).first?.id, 102)
    }

    func testDiscoverSeedsUseOnlyPositiveSignalsAndCoarseStrengths() throws {
        var loved = Book(id: "loved", title: "Loved", author: "Reader", format: .epub,
                         fileName: "loved.epub", size: 0, addedAt: .now, progression: 1,
                         readingStatus: .finished, personalRatingQuarterStars: 20)
        loved.hardcoverBookID = 11
        var finished = Book(id: "finished", title: "Finished", author: "Reader", format: .epub,
                            fileName: "finished.epub", size: 0, addedAt: .now, progression: 1,
                            readingStatus: .finished)
        finished.hardcoverBookID = 12
        var reading = Book(id: "reading", title: "Reading", author: "Reader", format: .epub,
                           fileName: "reading.epub", size: 0, addedAt: .now, progression: 0.2,
                           readingStatus: .reading)
        reading.hardcoverBookID = 13
        var disliked = Book(id: "disliked", title: "Disliked", author: "Reader", format: .epub,
                            fileName: "disliked.epub", size: 0, addedAt: .now, progression: 1,
                            readingStatus: .dnf, personalRatingQuarterStars: 20)
        disliked.hardcoverBookID = 14
        let feedbackBook = try XCTUnwrap(discoverCatalog().first)
        let seeds = HomeRecommendations.seeds(
            library: [loved, finished, reading, disliked], feedback: [feedbackBook.id: .moreLikeThis],
            feedbackBooks: [feedbackBook.id: feedbackBook]
        )
        XCTAssertEqual(seeds, [
            RecommendationSeed(bookID: 11, strength: 5),
            RecommendationSeed(bookID: feedbackBook.id, strength: 4),
            RecommendationSeed(bookID: 12, strength: 2),
            RecommendationSeed(bookID: 13, strength: 1)
        ])
    }

    func testDirectSimilarAffinityOutranksBroadCatalogCandidate() throws {
        let catalog = try discoverCatalog()
        let direct = RecommendationCandidate(book: catalog[0].book, genres: catalog[0].genres,
                                             moods: catalog[0].moods, affinity: 5)
        let broad = RecommendationCandidate(book: catalog[1].book, genres: catalog[1].genres,
                                            moods: catalog[1].moods)
        let picks = HomeRecommendations.ranked(candidates: [broad, direct], library: [], wishlist: [], feedback: [:])
        XCTAssertEqual(picks.first?.id, direct.id)
    }

    // MARK: Import

    func testImportMovesTheSingleMatchingWishlistISBNAndKeepsTheLocalEdition() async throws {
        let saved = wishlistBook(id: 42, isbns: ["0-14-032872-6"])
        let other = wishlistBook(id: 43)
        try await database.setWishlisted(saved, saved: true)
        try await database.setWishlisted(other, saved: true)
        let source = try wishlistPDF()
        defer { try? FileManager.default.removeItem(at: source) }
        let offline = BookImporter(database: database, storage: storage, openLibrary: nil, classifier: nil, hardcover: nil)

        let imported = try await offline.importBook(from: source) { _ in
            XCTFail("A unique ISBN match should move automatically")
        }
        await offline.waitForMetadata(bookID: imported.id)

        let remaining = try await database.wishlistBooks()
        XCTAssertEqual(remaining.map(\.id), [other.id])
        XCTAssertEqual(imported.hardcoverBookID, saved.id)
        XCTAssertEqual(imported.isbn, "9780140328721")
        XCTAssertEqual(imported.pageCount, 1)
        XCTAssertNotNil(imported.coverFileName)
        XCTAssertEqual(imported.readingStatus, .tbr)
    }

    func testImportMovesAWishlistWorkVerifiedByAnISBNFromAnotherEdition() async throws {
        let saved = wishlistBook(id: 42, isbns: ["9780140328738"])
        try await database.setWishlisted(saved, saved: true)
        let source = try wishlistPDF()
        defer { try? FileManager.default.removeItem(at: source) }
        let importer = BookImporter(database: database, storage: storage, openLibrary: nil, classifier: nil,
                                    hardcover: WishlistCatalogStub(verifiedISBN: "9780140328721"))

        let imported = try await importer.importBook(from: source) { _ in
            XCTFail("An ISBN-verified work match should move automatically")
        }
        await importer.waitForMetadata(bookID: imported.id)

        let remaining = try await database.wishlistBooks()
        let linked = try await database.book(id: imported.id)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(linked?.hardcoverBookID, saved.id)
        XCTAssertEqual(linked?.coverFileName, imported.coverFileName)
        XCTAssertEqual(linked?.isbn, imported.isbn)
    }

    func testImportFindsAnISBNAlongsideThePrimaryEPUBIdentifier() async throws {
        let saved = wishlistBook(id: 42, isbns: ["9780140328721"])
        try await database.setWishlisted(saved, saved: true)
        let offline = BookImporter(database: database, storage: storage, openLibrary: nil, classifier: nil, hardcover: nil)

        let imported = try await offline.importBook(from: fixture("secondary-isbn", "epub"))
        await offline.waitForMetadata(bookID: imported.id)

        let remaining = try await database.wishlistBooks()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(imported.isbn, "9780140328721")
        XCTAssertEqual(imported.hardcoverBookID, saved.id)
    }

    func testAmbiguousImportWaitsForSelectionAndPreservesTheOtherWishlistEntry() async throws {
        let catalogMatch = wishlistBook(id: 42, isbns: ["0-14-032872-6"])
        let selected = wishlistBook(id: 43, isbns: ["9780140328721"])
        try await database.setWishlisted(catalogMatch, saved: true)
        try await database.setWishlisted(selected, saved: true)
        let source = try wishlistPDF()
        defer { try? FileManager.default.removeItem(at: source) }
        let importer = BookImporter(database: database, storage: storage, openLibrary: nil, classifier: nil,
                                    hardcover: WishlistCatalogStub())
        var suggestion: WishlistImportSuggestion?

        let imported = try await importer.importBook(from: source) { suggestion = $0 }
        await importer.waitForMetadata(bookID: imported.id)

        let review = try XCTUnwrap(suggestion)
        let before = try await database.wishlistBooks()
        XCTAssertEqual(Set(review.candidates.map(\.id)), Set([catalogMatch.id, selected.id]))
        XCTAssertEqual(Set(before.map(\.id)), Set([catalogMatch.id, selected.id]))

        try await importer.resolveWishlistSuggestion(review, savedBookID: selected.id)
        let remaining = try await database.wishlistBooks()
        let linked = try await database.book(id: imported.id)
        XCTAssertEqual(remaining.map(\.id), [catalogMatch.id])
        XCTAssertEqual(linked?.hardcoverBookID, selected.id)
        XCTAssertTrue(linked?.hardcoverGenres.isEmpty == true)
    }

    func testTitleAndAuthorSuggestionCanBeSkipped() async throws {
        let saved = wishlistBook(id: 42)
        try await database.setWishlisted(saved, saved: true)
        let source = try metadataPDF()
        defer { try? FileManager.default.removeItem(at: source) }
        let offline = BookImporter(database: database, storage: storage, openLibrary: nil, classifier: nil, hardcover: nil)
        var suggestion: WishlistImportSuggestion?

        let imported = try await offline.importBook(from: source) { suggestion = $0 }
        await offline.waitForMetadata(bookID: imported.id)

        let review = try XCTUnwrap(suggestion)
        XCTAssertEqual(review.candidates.map(\.id), [saved.id])
        try await offline.resolveWishlistSuggestion(review, savedBookID: nil)
        let remaining = try await database.wishlistBooks()
        let linked = try await database.book(id: imported.id)
        XCTAssertEqual(remaining.map(\.id), [saved.id])
        XCTAssertNil(linked?.hardcoverBookID)
    }

    private func wishlistBook(id: Int, isbns: [String] = []) -> DiscoveryBook {
        DiscoveryBook(id: id, title: "Metadata Test", author: "Test Author", description: nil,
                      coverURL: nil, alternateCoverURLs: nil, isbns: isbns, language: "en")
    }

    private func wishlistPDF() throws -> URL {
        try metadataPDF(xmp: """
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:identifier>urn:isbn:9780140328721</dc:identifier>
                </rdf:Description>
            </rdf:RDF>
            """)
    }

    private struct WishlistCatalogStub: HardcoverEnriching {
        var verifiedISBN: String?

        func metadata(for book: Book) async throws -> HardcoverMetadata? {
            HardcoverMetadata(bookID: 42, description: nil, series: [], genres: ["Fantasy"], pages: nil)
        }

        func metadata(matchingISBN isbn: String) async throws -> HardcoverMetadata? {
            guard isbn == verifiedISBN else { return nil }
            return HardcoverMetadata(bookID: 42, description: nil, series: [], genres: ["Fantasy"], pages: nil)
        }
    }

    func testBookDetailsDescriptionDisplaysTextWithoutMarkup() {
        let text = BookDetailsText.description("<p>A journey &amp; a discovery.</p><p>Second paragraph.</p><img src='https://example.org/cover.jpg'><script>hidden()</script>")
        XCTAssertTrue(text?.contains("A journey & a discovery.") == true)
        XCTAssertTrue(text?.contains("Second paragraph.") == true)
        XCTAssertFalse(text?.contains("<") == true)
        XCTAssertFalse(text?.contains("hidden()") == true)
        XCTAssertNil(BookDetailsText.description("<p>  </p>"))
        XCTAssertNil(BookDetailsText.description(nil))
    }

    func testImportsEpubWithMetadataAndCover() async throws {
        let book = try await importer.importBook(from: fixture("sample", "epub"))
        XCTAssertEqual(book.title, "The Lighthouse Keeper")
        XCTAssertEqual(book.author, "Avery Quinn")
        XCTAssertEqual(book.format, .epub)
        XCTAssertEqual(book.description, "A keeper watches over an isolated island.")
        XCTAssertEqual(book.series, [
            BookSeries(name: "Island Stories", position: 2.5),
            BookSeries(name: "Coastal Tales", position: nil)
        ])
        XCTAssertEqual(book.subjects, ["Fiction", "Sea stories"])
        XCTAssertEqual(book.languages, ["en", "vi"])
        XCTAssertGreaterThan(book.size, 0)
        XCTAssertEqual(book.progression, 0)
        XCTAssertEqual(book.readingStatus, .tbr)
        XCTAssertNotNil(book.coverFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.url(for: book.fileName).path))
        XCTAssertNotNil(UIImage(contentsOfFile: storage.url(for: book.coverFileName!).path))
        let saved = try await database.allBooks()
        XCTAssertEqual(saved.map(\.id), [book.id])
        XCTAssertEqual(saved[0].readingStatus, .tbr)
        XCTAssertEqual(saved[0].description, book.description)
        XCTAssertEqual(saved[0].series, book.series)
        XCTAssertEqual(saved[0].subjects, book.subjects)
        XCTAssertEqual(saved[0].languages, book.languages)
        // SQLite keeps dates to the millisecond.
        XCTAssertEqual(saved[0].addedAt.timeIntervalSince1970, book.addedAt.timeIntervalSince1970, accuracy: 0.001)
    }

    func testImportsPdfWithFirstPageAsCover() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        XCTAssertEqual(book.title, "Field Notes")
        XCTAssertEqual(book.author, "Jordan Lee")
        XCTAssertEqual(book.format, .pdf)
        XCTAssertNil(book.description)
        XCTAssertTrue(book.series.isEmpty)
        XCTAssertTrue(book.subjects.isEmpty)
        XCTAssertTrue(book.languages.isEmpty)
        let cover = try XCTUnwrap(UIImage(contentsOfFile: storage.url(for: XCTUnwrap(book.coverFileName)).path))
        // US Letter proportions, from rendering page 1.
        XCTAssertEqual(cover.size.height / cover.size.width, 792.0 / 612.0, accuracy: 0.02)
    }

    func testRejectsFilesThatAreNotBooks() async throws {
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("notes.txt")
        try "hello".write(to: text, atomically: true, encoding: .utf8)
        do {
            try await importer.importBook(from: text)
            XCTFail("Expected an error")
        } catch let error as ImportError {
            XCTAssertEqual(error, .unsupportedFile("notes.txt"))
        }
        XCTAssertEqual(try filesInStorage(), [])
        let saved = try await database.allBooks()
        XCTAssertTrue(saved.isEmpty)
    }

    func testImportsPDFXMPMetadataAndStoresIt() async throws {
        let source = try metadataPDF(xmp: """
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <r:Description xmlns:d="http://purl.org/dc/elements/1.1/"
                xmlns:terms="http://purl.org/dc/terms/"
                xmlns:c="http://calibre-ebook.com/xmp-namespace"
                xmlns:s="http://calibre-ebook.com/xmp-namespace-series-index">
                <d:description><r:Alt>
                    <r:li xml:lang="vi">Other translation</r:li>
                    <r:li xml:lang="x-default">  A journey &amp; a discovery.  </r:li>
                </r:Alt></d:description>
                <d:subject><r:Bag><r:li>Travel</r:li><r:li>  Islands </r:li><r:li>travel</r:li><r:li> </r:li></r:Bag></d:subject>
                <d:language><r:Bag><r:li>en-GB</r:li><r:li>vi</r:li></r:Bag></d:language>
                <terms:issued>2008-10-15</terms:issued>
                <c:series><r:Description><r:value>Island Stories</r:value><s:series_index>2.5</s:series_index></r:Description></c:series>
                <c:series><r:Description><r:value>Coastal Tales</r:value><s:series_index>NaN</s:series_index></r:Description></c:series>
            </r:Description></r:RDF></x:xmpmeta>
            """, info: "/Subject (Older description) /Keywords (Old topic)", language: "fr")
        defer { try? FileManager.default.removeItem(at: source) }
        let book = try await importer.importBook(from: source)
        XCTAssertEqual(book.description, "A journey & a discovery.")
        XCTAssertEqual(book.series, [BookSeries(name: "Island Stories", position: 2.5), BookSeries(name: "Coastal Tales", position: nil)])
        XCTAssertEqual(book.subjects, ["Travel", "Islands"])
        XCTAssertEqual(book.languages, ["en-GB", "vi"])
        XCTAssertNotNil(book.coverFileName)
        let fetched = try await database.book(id: book.id)
        let saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.description, book.description)
        XCTAssertEqual(saved.series, book.series)
        XCTAssertEqual(saved.subjects, book.subjects)
        XCTAssertEqual(saved.languages, book.languages)
        XCTAssertEqual(saved.publicationYear?.label, "Edition Year")
        XCTAssertEqual(saved.publicationYear?.year, 2008)
    }

    func testImportsPDFDocumentPropertiesWithoutXMP() async throws {
        let source = try metadataPDF(info: "/Subject (  Notes about coastal life.  ) /Keywords (Travel; Islands, travel) /CreationDate (D:20260101000000Z)", language: "vi")
        defer { try? FileManager.default.removeItem(at: source) }
        let book = try await importer.importBook(from: source)
        XCTAssertEqual(book.description, "Notes about coastal life.")
        XCTAssertEqual(book.subjects, ["Travel", "Islands"])
        XCTAssertEqual(book.languages, ["vi"])
        XCTAssertTrue(book.series.isEmpty)
        XCTAssertNil(book.publicationYear)
    }

    func testMalformedPDFXMPFallsBackToDocumentProperties() async throws {
        let source = try metadataPDF(xmp: "<broken><description>Partial value", info: "/Subject (Fallback description) /Keywords (History)", language: "en")
        defer { try? FileManager.default.removeItem(at: source) }
        let book = try await importer.importBook(from: source)
        XCTAssertEqual(book.description, "Fallback description")
        XCTAssertEqual(book.subjects, ["History"])
        XCTAssertEqual(book.languages, ["en"])
    }

    func testPDFCompactXMPAndUnknownNamespaces() async throws {
        let source = try metadataPDF(xmp: """
            <r:RDF xmlns:r="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <r:Description xmlns:d="http://purl.org/dc/elements/1.1/"
                xmlns:p="http://ns.adobe.com/pdf/1.3/"
                xmlns:other="https://example.org/unrelated/"
                d:description="Short description" d:language="en" p:Keywords="Fiction; Sea stories">
                <other:series>Not a recognized series field</other:series>
                <other:subject>Not a subject</other:subject>
            </r:Description></r:RDF>
            """)
        defer { try? FileManager.default.removeItem(at: source) }
        let book = try await importer.importBook(from: source)
        XCTAssertEqual(book.description, "Short description")
        XCTAssertEqual(book.subjects, ["Fiction", "Sea stories"])
        XCTAssertEqual(book.languages, ["en"])
        XCTAssertTrue(book.series.isEmpty)
    }

    /// A real, minimal PDF with optional Info, catalog language, and XMP stream.
    private func metadataPDF(xmp: String? = nil, info: String = "", language: String? = nil) throws -> URL {
        let languageEntry = language.map { "/Lang (\($0))" } ?? ""
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R \(languageEntry) \(xmp == nil ? "" : "/Metadata 5 0 R") >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
            "<< /Title (Metadata Test) /Author (Test Author) \(info) >>"
        ]
        if let xmp {
            objects.append("<< /Type /Metadata /Subtype /XML /Length \(xmp.utf8.count) >>\nstream\n\(xmp)\nendstream")
        }
        var data = Data("%PDF-1.7\n".utf8)
        var offsets = [Int]()
        for (index, object) in objects.enumerated() {
            offsets.append(data.count)
            data.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        let xref = data.count
        data.append(Data("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n".utf8))
        for offset in offsets { data.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        data.append(Data("trailer\n<< /Size \(objects.count + 1) /Root 1 0 R /Info 4 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try data.write(to: url)
        return url
    }

    func testCleansUpWhenABookCannotBeOpened() async throws {
        // Looks like an EPUB (zip signature) but isn't one.
        let broken = FileManager.default.temporaryDirectory.appendingPathComponent("broken.epub")
        try Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x01]).write(to: broken)
        do {
            try await importer.importBook(from: broken)
            XCTFail("Expected an error")
        } catch {}
        XCTAssertEqual(try filesInStorage(), [])
    }

    func testDeleteRemovesTheBookAndItsFiles() async throws {
        let book = try await importer.importBook(from: fixture("sample", "epub"))
        try await importer.delete(book)
        let saved = try await database.allBooks()
        XCTAssertTrue(saved.isEmpty)
        XCTAssertEqual(try filesInStorage(), [])
    }

    // MARK: Progress

    func testImportsEpubWithoutOptionalMetadata() async throws {
        // This fixture has only title, author and language.
        let source = try fixture("minimal", "epub")
        let book = try await importer.importBook(from: source)
        XCTAssertNil(book.description)
        XCTAssertTrue(book.series.isEmpty)
        XCTAssertTrue(book.subjects.isEmpty)
        XCTAssertEqual(book.languages, ["en"])
        let fetched = try await database.book(id: book.id)
        let saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.series, [])
        XCTAssertEqual(saved.subjects, [])
    }

    func testMetadataMigrationPreservesExistingBooksAndProgress() async throws {
        let queue = try DatabaseQueue()
        try await queue.write { db in
            // Simulate an existing v1 library before the new columns existed.
            try db.execute(sql: """
                CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES ('v1');
                CREATE TABLE book (
                    id TEXT PRIMARY KEY, title TEXT NOT NULL, author TEXT NOT NULL,
                    format TEXT NOT NULL, fileName TEXT NOT NULL, coverFileName TEXT,
                    size INTEGER NOT NULL, addedAt DATETIME NOT NULL,
                    lastOpenedAt DATETIME, locator TEXT, progression DOUBLE NOT NULL DEFAULT 0
                );
                INSERT INTO book VALUES (
                    'legacy', 'Existing Book', 'Author', 'epub', 'legacy.epub', NULL,
                    100, '2026-01-01 00:00:00', NULL, '{"href":"chapter.xhtml"}', 0.42
                );
                """)
        }
        let migrated = try AppDatabase(queue)
        let fetched = try await migrated.book(id: "legacy")
        let book = try XCTUnwrap(fetched)
        XCTAssertEqual(book.title, "Existing Book")
        XCTAssertEqual(book.progression, 0.42)
        XCTAssertEqual(book.readingStatus, .tbr)
        XCTAssertNil(book.startedReadingAt)
        XCTAssertNil(book.finishedReadingAt)
        XCTAssertEqual(book.locator, #"{"href":"chapter.xhtml"}"#)
        XCTAssertNil(book.description)
        XCTAssertEqual(book.series, [])
        XCTAssertEqual(book.subjects, [])
        XCTAssertEqual(book.languages, [])
        XCTAssertFalse(book.didReadEmbeddedEditionYear)
        XCTAssertNil(book.publicationYear)
    }

    func testSavesProgressAndLastOpened() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        try await database.saveProgress(id: book.id, locator: #"{"href":"x"}"#, progression: 1.4)
        try await database.markOpened(id: book.id, at: Date(timeIntervalSince1970: 100))
        try await database.markReadingIfTBR(id: book.id)
        let firstReading = try await database.book(id: book.id)
        let startedAt = try XCTUnwrap(firstReading?.startedReadingAt)
        try await database.setReadingStatus(.dnf, for: [book.id])
        let abandoned = try await database.book(id: book.id)
        XCTAssertEqual(abandoned?.readingStatus, .dnf)
        try await database.setReadingStatus(.reading, for: [book.id])
        let fetched = try await database.book(id: book.id)
        let saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.locator, #"{"href":"x"}"#)
        XCTAssertEqual(saved.progression, 1) // clamped
        XCTAssertEqual(saved.readingStatus, .reading)
        XCTAssertEqual(saved.startedReadingAt, startedAt)
        XCTAssertEqual(saved.lastOpenedAt, Date(timeIntervalSince1970: 100))
    }

    func testTotalReadingTimeIncludesAllDaysAndOnlyTheSelectedBook() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        let other = try await importer.importBook(from: fixture("sample", "epub"))
        let midnight = Date(timeIntervalSince1970: 86_400)
        let start = midnight.addingTimeInterval(-60)
        let end = midnight.addingTimeInterval(30)

        try await database.recordReading(id: book.id, from: start, to: end)
        try await database.recordReading(id: book.id, from: start, to: end)
        try await database.recordReading(id: book.id, from: end, to: end.addingTimeInterval(45))
        try await database.recordReading(id: other.id, from: start, to: end)

        var totals = database.observeTotalReadingTime(id: book.id).makeAsyncIterator()
        let total = try await totals.next()
        XCTAssertEqual(total, 135)
    }

    func testStatsAuthorCountsRankTopFiveByBookCountThenName() throws {
        let authors = ["Beta", "Alpha", "Beta", "Alpha", "Gamma", "Delta", "Epsilon", "Zeta", "Beta", "  "]
        let books = authors.enumerated().map { index, author in
            Book(id: "\(index)", title: "Book \(index)", author: author, format: .epub,
                 fileName: "\(index).epub", size: 0, addedAt: .now, progression: 0)
        }

        XCTAssertEqual(StatsAuthorCount.ranking(books: books), [
            StatsAuthorCount(author: "Beta", count: 3),
            StatsAuthorCount(author: "Alpha", count: 2),
            StatsAuthorCount(author: "Delta", count: 1),
            StatsAuthorCount(author: "Epsilon", count: 1),
            StatsAuthorCount(author: "Gamma", count: 1)
        ])
    }

    func testStatsGenreSharesSplitBooksAndIgnoreBooksWithoutGenres() throws {
        let start = Date(timeIntervalSince1970: 86_400)
        let end = start.addingTimeInterval(86_400)
        func book(_ id: String, _ genres: [BookGenre], status: ReadingStatus = .finished, finish: Date?) -> Book {
            Book(id: id, title: id, author: "Author", format: .epub, fileName: "\(id).epub",
                 genres: genres, size: 0, addedAt: start, progression: 0.5, readingStatus: status, finishedReadingAt: finish)
        }
        let books = [
            book("mixed", [.fantasy, .mystery, .fantasy], finish: start),
            book("fantasy", [.fantasy], finish: start),
            book("older", [], finish: nil),
            book("later", [.history], finish: end),
            book("reading", [.romance], status: .reading, finish: nil)
        ]

        let allTime = StatsGenreShare.distribution(books: books)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: allTime.map { ($0.category, $0.fraction) }),
                       [.genre(.fantasy): 0.375, .genre(.mystery): 0.125,
                        .genre(.history): 0.25, .genre(.romance): 0.25])
        XCTAssertTrue(StatsGenreShare.distribution(books: []).isEmpty)
        XCTAssertTrue(StatsGenreShare.distribution(books: [book("unknown", [], finish: nil)]).isEmpty)
    }

    func testStatsGenreSharesKeepFiveCategoriesAndGroupTheRemainingShare() throws {
        let genres: [[BookGenre]] = [[], [.fantasy], [.mystery], [.history], [.romance], [.horror], [.memoir]]
        let books = genres.enumerated().map { index, tags in
            Book(id: "\(index)", title: "Book \(index)", author: "Author", format: .epub, fileName: "\(index).epub",
                 genres: tags, size: 0, addedAt: .now, progression: 1, readingStatus: .finished)
        }
        let shares = StatsGenreShare.distribution(books: books)
        XCTAssertEqual(shares.count, 6)
        XCTAssertEqual(shares.last?.category, .others)
        XCTAssertEqual(try XCTUnwrap(shares.last?.fraction), 1.0 / 6, accuracy: 0.0001)
        XCTAssertEqual(shares.reduce(0) { $0 + $1.fraction }, 1, accuracy: 0.0001)
        let fiveOnly = StatsGenreShare.distribution(books: Array(books.dropLast()))
        XCTAssertEqual(fiveOnly.count, 5)
        XCTAssertFalse(fiveOnly.contains { $0.category == .others })
    }

    func testStatsMoodSharesSplitBooksAndIgnoreBooksWithoutMoods() throws {
        let start = Date(timeIntervalSince1970: 86_400)
        let end = start.addingTimeInterval(86_400)
        func book(_ id: String, _ moods: [String]?, status: ReadingStatus = .finished, finish: Date?) -> Book {
            Book(id: id, title: id, author: "Author", format: .epub, fileName: "\(id).epub",
                 hardcoverMoods: moods, size: 0, addedAt: start, progression: 0.5,
                 readingStatus: status, finishedReadingAt: finish)
        }
        let books = [
            book("mixed", ["Hopeful", #"["Reflective"]"#, "hopeful"], finish: start),
            book("hopeful", ["Hopeful"], finish: start),
            book("older", nil, finish: nil),
            book("later", ["Tense"], finish: end),
            book("reading", ["Funny"], status: .reading, finish: nil)
        ]

        let allTime = StatsMoodShare.distribution(books: books)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: allTime.map { ($0.category, $0.fraction) }),
                       [.mood("hopeful"): 0.375, .mood("reflective"): 0.125,
                        .mood("tense"): 0.25, .mood("funny"): 0.25])
        XCTAssertTrue(StatsMoodShare.distribution(books: []).isEmpty)
        XCTAssertTrue(StatsMoodShare.distribution(books: [book("unknown", nil, finish: nil)]).isEmpty)
    }

    func testStatsMoodSharesKeepFiveCategoriesAndGroupTheRemainingShare() throws {
        let moods: [[String]?] = [nil, ["Adventurous"], ["Dark"], ["Funny"], ["Hopeful"], ["Reflective"], ["Tense"]]
        let books = moods.enumerated().map { index, tags in
            Book(id: "\(index)", title: "Book \(index)", author: "Author", format: .epub, fileName: "\(index).epub",
                 hardcoverMoods: tags, size: 0, addedAt: .now, progression: 1, readingStatus: .finished)
        }
        let shares = StatsMoodShare.distribution(books: books)
        XCTAssertEqual(shares.count, 6)
        XCTAssertEqual(shares.last?.category, .others)
        XCTAssertEqual(try XCTUnwrap(shares.last?.fraction), 1.0 / 6, accuracy: 0.0001)
        XCTAssertEqual(shares.reduce(0) { $0 + $1.fraction }, 1, accuracy: 0.0001)
        let fiveOnly = StatsMoodShare.distribution(books: Array(books.dropLast()))
        XCTAssertEqual(fiveOnly.count, 5)
        XCTAssertFalse(fiveOnly.contains { $0.category == .others })
    }

    func testStatsMoodSharesPreferPersonalMoodsAndFallBackWhenCleared() throws {
        let personal = Book(id: "personal", title: "Personal", author: "Author", format: .epub,
                            fileName: "personal.epub", hardcoverMoods: ["Dark"], size: 0, addedAt: .now,
                            progression: 1, readingStatus: .finished, personalMoods: [.hopeful, .reflective])
        let cleared = Book(id: "cleared", title: "Cleared", author: "Author", format: .epub,
                           fileName: "cleared.epub", hardcoverMoods: ["Tense"], size: 0, addedAt: .now,
                           progression: 1, readingStatus: .finished, personalMoods: [])

        let shares = StatsMoodShare.distribution(books: [personal, cleared])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: shares.map { ($0.category, $0.fraction) }),
                       [.mood("hopeful"): 0.25, .mood("reflective"): 0.25, .mood("tense"): 0.5])
        XCTAssertFalse(shares.contains { $0.category == .mood("dark") })
    }

    func testReadingTotalsUseFinishDatesAndClipRecordedProgressToSelectedPeriod() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 7 * 3_600))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 2, day: 1)))
        let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: start))
        let year = try XCTUnwrap(calendar.dateInterval(of: .year, for: start))

        let first = Book(id: "dated", title: "Dated book", author: "Author", format: .pdf, fileName: "dated.pdf",
                         pageCount: 100, size: 0, addedAt: start, progression: 1, readingStatus: .finished,
                         startedReadingAt: start.addingTimeInterval(-86_400), finishedReadingAt: start)
        let second = Book(id: "legacy", title: "Older book", author: "Author", format: .epub, fileName: "legacy.epub",
                          size: 0, addedAt: start, progression: 1, readingStatus: .finished)
        let third = Book(id: "next-month", title: "Another book", author: "Author", format: .epub, fileName: "other.epub",
                         size: 0, addedAt: start, progression: 1, readingStatus: .finished,
                         startedReadingAt: month.end.addingTimeInterval(-259_200), finishedReadingAt: month.end)
        try await database.insert(first)
        try await database.insert(second)
        try await database.insert(third)
        try await database.recordReading(id: first.id, from: start.addingTimeInterval(-30), to: start.addingTimeInterval(30),
                                         progressAdvanced: 0.2)
        try await database.recordReading(id: second.id, from: start.addingTimeInterval(30), to: start.addingTimeInterval(50),
                                         progressAdvanced: 0.3)
        try await database.recordReading(id: first.id, from: month.end, to: month.end.addingTimeInterval(10),
                                         progressAdvanced: 0.1)

        let expected: [(DateInterval?, Int, Double, Double, Double)] = [
            (month, 1, 10, 50, 86_400), (year, 2, 30, 90, 172_800), (nil, 3, 30, 90, 172_800)
        ]
        for (period, books, pages, seconds, averageFinish) in expected {
            var updates = database.observeReadingTotals(in: period).makeAsyncIterator()
            let result = try await updates.next()
            let totals = try XCTUnwrap(result)
            XCTAssertEqual(totals.booksRead, books)
            XCTAssertEqual(try XCTUnwrap(totals.pagesRead), pages, accuracy: 0.001)
            XCTAssertEqual(totals.readingSeconds, seconds, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(totals.averageFinishSeconds), averageFinish, accuracy: 0.001)
        }
    }

    func testDailyReadingStatsSumReadingTimeAcrossLocalMidnightAndMonthBoundaries() async throws {
        let first = try await importer.importBook(from: fixture("sample", "pdf"))
        let second = try await importer.importBook(from: fixture("sample", "epub"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 7 * 3_600))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 4, day: 1)))
        let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: start))
        let nextDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: start))

        try await database.recordReading(id: first.id, from: start.addingTimeInterval(-90), to: start.addingTimeInterval(30))
        try await database.recordReading(id: first.id, from: start.addingTimeInterval(80), to: start.addingTimeInterval(120))
        try await database.recordReading(id: second.id, from: start.addingTimeInterval(120), to: start.addingTimeInterval(180))
        try await database.recordReading(id: first.id, from: nextDay.addingTimeInterval(-10), to: nextDay.addingTimeInterval(30))
        try await database.recordReading(id: second.id, from: nextDay.addingTimeInterval(40), to: nextDay.addingTimeInterval(85))
        try await database.recordReading(id: first.id, from: month.end, to: month.end.addingTimeInterval(60))

        var dailyBooks = database.observeDailyMostReadBooks(in: month, calendar: calendar).makeAsyncIterator()
        let winners = try await dailyBooks.next()
        XCTAssertEqual(winners, [start: first.id, nextDay: second.id])

        var dailyReadingTime = database.observeDailyReadingTime(in: month, calendar: calendar).makeAsyncIterator()
        let totals = try await dailyReadingTime.next()
        XCTAssertEqual(totals, [start: 140, nextDay: 75])
    }

    func testReadingStreakRequiresOneMinuteAndIncludesToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 12)))
        let start = calendar.startOfDay(for: today)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: start))
        let twoDaysAgo = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: start))

        let streak = ReadingStreakSummary.calculate(
            dailySeconds: [start: 60, yesterday: 90, twoDaysAgo: 59],
            now: today,
            calendar: calendar
        )

        XCTAssertEqual(streak.currentDays, 2)
        XCTAssertTrue(streak.hasReadToday)
        XCTAssertEqual(streak.recentDays.count, 7)
        XCTAssertEqual(streak.recentDays.suffix(3).map(\.isComplete), [false, true, true])
    }

    func testReadingStreakRemainsActiveUntilEndOfToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3_600))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 8)))
        let start = calendar.startOfDay(for: today)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: start))
        let twoDaysAgo = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: start))

        let streak = ReadingStreakSummary.calculate(
            dailySeconds: [yesterday: 60, twoDaysAgo: 120],
            now: today,
            calendar: calendar
        )

        XCTAssertEqual(streak.currentDays, 2)
        XCTAssertFalse(streak.hasReadToday)
        XCTAssertFalse(try XCTUnwrap(streak.recentDays.last).isComplete)
    }

    func testReadingStatsFilterActivityByCurrentStatus() async throws {
        let reading = try await importer.importBook(from: fixture("sample", "pdf"))
        let dnf = try await importer.importBook(from: fixture("sample", "epub"))
        try await database.setReadingStatus(.reading, for: [reading.id])
        try await database.setReadingStatus(.dnf, for: [dnf.id])

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = Date(timeIntervalSince1970: 86_400)
        let day = try XCTUnwrap(calendar.dateInterval(of: .day, for: start))
        try await database.recordReading(id: reading.id, from: start, to: start.addingTimeInterval(30),
                                         sessionID: "reading", progressAdvanced: 0.1)
        try await database.recordReading(id: dnf.id, from: start, to: start.addingTimeInterval(90),
                                         sessionID: "dnf", progressAdvanced: 0.2)

        var totalsUpdates = database.observeReadingTotals(in: day, status: .reading).makeAsyncIterator()
        let totalsUpdate = try await totalsUpdates.next()
        let totals = try XCTUnwrap(totalsUpdate)
        XCTAssertEqual(totals.readingSeconds, 30)

        var dailyUpdates = database.observeDailyReadingTime(in: day, calendar: calendar,
                                                             status: .reading).makeAsyncIterator()
        let daily = try await dailyUpdates.next()
        XCTAssertEqual(daily, [day.start: 30])

        var timeOfDayUpdates = database.observeReadingTimeOfDay(in: day, calendar: calendar,
                                                                 status: .reading).makeAsyncIterator()
        let timeOfDayUpdate = try await timeOfDayUpdates.next()
        let timeOfDay = try XCTUnwrap(timeOfDayUpdate)
        XCTAssertEqual(timeOfDay.readingSeconds[.night], 30)
        XCTAssertEqual(timeOfDay.longestSession?.seconds, 30)
    }

    func testReadingActivityGroupsCheckpointsAndMeasuresSpeedUsingNewIntervals() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        let other = try await importer.importBook(from: fixture("sample", "epub"))
        let start = Date(timeIntervalSince1970: 86_400)

        try await database.recordReading(id: book.id, from: start, to: start.addingTimeInterval(15))
        try await database.recordReading(id: book.id, from: start.addingTimeInterval(15), to: start.addingTimeInterval(30))
        try await database.recordReading(id: book.id, from: start.addingTimeInterval(60), to: start.addingTimeInterval(75))
        try await database.recordReading(id: book.id, from: start.addingTimeInterval(90), to: start.addingTimeInterval(105),
                                         sessionID: "first", progressAdvanced: 0.01)
        // A pause for reader controls should not count as picking up the book again.
        try await database.recordReading(id: book.id, from: start.addingTimeInterval(120), to: start.addingTimeInterval(135),
                                         sessionID: "first", progressAdvanced: 0)
        try await database.recordReading(id: book.id, from: start.addingTimeInterval(135), to: start.addingTimeInterval(165),
                                         sessionID: "second", progressAdvanced: 0.02)
        try await database.recordReading(id: other.id, from: start, to: start.addingTimeInterval(100),
                                         sessionID: "other", progressAdvanced: 0.1)

        var updates = database.observeReadingActivity(id: book.id).makeAsyncIterator()
        let first = try await updates.next()
        let activity = try XCTUnwrap(first)
        XCTAssertEqual(activity.sessions, 4)
        XCTAssertEqual(activity.totalSeconds, 105)
        XCTAssertEqual(activity.averageSessionSeconds, 26.25)
        XCTAssertEqual(activity.measuredSeconds, 60)
        XCTAssertNil(activity.pagesPerMinute(pageCount: nil))
        XCTAssertEqual(try XCTUnwrap(activity.pagesPerMinute(pageCount: 200)), 6, accuracy: 0.001)
    }

    func testReadingTimeOfDaySplitsHoursAndCountsActualSessionStarts() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 7 * 3_600))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 5, day: 1)))
        let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: midnight))
        let morning = midnight.addingTimeInterval(6 * 3_600)
        let afternoon = midnight.addingTimeInterval(18 * 3_600 - 60)

        try await database.recordReading(id: book.id, from: midnight.addingTimeInterval(-120),
                                         to: midnight.addingTimeInterval(60), sessionID: "previous")
        try await database.recordReading(id: book.id, from: morning, to: morning.addingTimeInterval(30),
                                         sessionID: "previous")
        try await database.recordReading(id: book.id, from: morning.addingTimeInterval(60),
                                         to: morning.addingTimeInterval(90), sessionID: "morning")
        try await database.recordReading(id: book.id, from: morning.addingTimeInterval(120),
                                         to: morning.addingTimeInterval(150), sessionID: "morning")
        try await database.recordReading(id: book.id, from: morning.addingTimeInterval(180),
                                         to: morning.addingTimeInterval(240))
        try await database.recordReading(id: book.id, from: morning.addingTimeInterval(240),
                                         to: morning.addingTimeInterval(300))
        try await database.recordReading(id: book.id, from: afternoon, to: afternoon.addingTimeInterval(120),
                                         sessionID: "longest")
        try await database.recordReading(id: book.id, from: afternoon.addingTimeInterval(180),
                                         to: afternoon.addingTimeInterval(780), sessionID: "longest")
        try await database.recordReading(id: book.id, from: month.end, to: month.end.addingTimeInterval(60))

        var updates = database.observeReadingTimeOfDay(in: month, calendar: calendar).makeAsyncIterator()
        let result = try await updates.next()
        let stats = try XCTUnwrap(result)
        XCTAssertEqual(stats.readingSeconds, [.morning: 210, .afternoon: 60, .evening: 660, .night: 60])
        XCTAssertEqual(stats.sessionStarts, [.morning: 2, .afternoon: 1])
        XCTAssertEqual(stats.longestSession?.start, afternoon)
        XCTAssertEqual(stats.longestSession?.seconds, 720)
    }

    func testFinishDateTracksTransitionsToFinished() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        XCTAssertNil(book.finishedReadingAt)

        let finished = try await database.setReadingStatus(.finished, for: [book.id])
        let date = try XCTUnwrap(finished?.finishedReadingAt)
        try await database.setReadingStatus(.finished, for: [book.id])
        let unchanged = try await database.book(id: book.id)
        XCTAssertEqual(unchanged?.finishedReadingAt, date)

        try await database.setReadingStatus(.reading, for: [book.id])
        let reopened = try await database.book(id: book.id)
        XCTAssertNil(reopened?.finishedReadingAt)
        XCTAssertNotNil(reopened?.startedReadingAt)
    }

    func testDidNotFinishDateTracksTransitionsToDNF() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        XCTAssertNil(book.didNotFinishAt)

        try await database.setReadingStatus(.dnf, for: [book.id])
        let savedAbandoned = try await database.book(id: book.id)
        let abandoned = try XCTUnwrap(savedAbandoned)
        let date = try XCTUnwrap(abandoned.didNotFinishAt)
        XCTAssertNil(abandoned.finishedReadingAt)

        try await database.setReadingStatus(.dnf, for: [book.id])
        let unchanged = try await database.book(id: book.id)
        XCTAssertEqual(unchanged?.didNotFinishAt, date)

        try await database.setReadingStatus(.reading, for: [book.id])
        let resumed = try await database.book(id: book.id)
        XCTAssertNil(resumed?.didNotFinishAt)

        try await database.setReadingStatus(.dnf, for: [book.id])
        let abandonedAgain = try await database.book(id: book.id)
        XCTAssertNotNil(abandonedAgain?.didNotFinishAt)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(abandonedAgain?.didNotFinishAt), date)
    }

    func testPersonalReviewMigratesWholeStarsAndKeepsThoughtsWithoutRating() async throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v15-personal-reading")
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO book (id, title, author, format, fileName, size, addedAt, progression, personalRating)
                VALUES ('legacy', 'Existing Book', 'Author', 'epub', 'legacy.epub', 100, '2026-01-01 00:00:00', 0.42, 3)
                """)
        }

        let migrated = try AppDatabase(queue)
        let legacy = try await migrated.book(id: "legacy")
        XCTAssertEqual(legacy?.personalRatingQuarterStars, 12)
        XCTAssertNil(legacy?.personalRatingUpdatedAt)
        XCTAssertNil(legacy?.personalThoughts)

        try await migrated.savePersonalReview(quarterStars: 12, moods: [], thoughts: "Notes only", for: "legacy")
        let notesOnly = try await migrated.book(id: "legacy")
        XCTAssertNil(notesOnly?.personalRatingUpdatedAt)

        try await migrated.savePersonalReview(quarterStars: 12, moods: [], thoughts: "Notes only", for: "legacy",
                                              ratingWasEdited: true)
        let ratedAgain = try await migrated.book(id: "legacy")
        XCTAssertNotNil(ratedAgain?.personalRatingUpdatedAt)

        let thoughts = "First impression.\nA second thought."
        try await migrated.savePersonalReview(quarterStars: 15, moods: [], thoughts: thoughts, for: "legacy")
        let reviewed = try await migrated.book(id: "legacy")
        XCTAssertEqual(reviewed?.personalRatingQuarterStars, 15)
        XCTAssertNotNil(reviewed?.personalRatingUpdatedAt)
        XCTAssertEqual(reviewed?.personalThoughts, thoughts)

        let earlierRatingDate = Date(timeIntervalSince1970: 1_700_000_000)
        try await queue.write { db in
            try db.execute(sql: "UPDATE book SET personalRatingUpdatedAt = ? WHERE id = 'legacy'",
                           arguments: [earlierRatingDate])
        }
        try await migrated.savePersonalReview(quarterStars: 15, moods: [.reflective], thoughts: "Edited", for: "legacy")
        let edited = try await migrated.book(id: "legacy")
        XCTAssertEqual(edited?.personalRatingUpdatedAt, earlierRatingDate)

        try await migrated.savePersonalReview(quarterStars: 16, moods: [], thoughts: thoughts, for: "legacy")
        let rerated = try await migrated.book(id: "legacy")
        XCTAssertGreaterThan(try XCTUnwrap(rerated?.personalRatingUpdatedAt), earlierRatingDate)

        try await migrated.savePersonalReview(quarterStars: nil, moods: [], thoughts: thoughts, for: "legacy")
        let cleared = try await migrated.book(id: "legacy")
        XCTAssertNil(cleared?.personalRatingQuarterStars)
        XCTAssertNil(cleared?.personalRatingUpdatedAt)
        XCTAssertEqual(cleared?.personalThoughts, thoughts)
        XCTAssertEqual(cleared?.progression, 0.42)

        try await migrated.savePersonalReview(quarterStars: nil, moods: [], thoughts: "Updated thoughts", for: "legacy")
        let thoughtsOnly = try await migrated.book(id: "legacy")
        XCTAssertNil(thoughtsOnly?.personalRatingQuarterStars)
        XCTAssertEqual(thoughtsOnly?.personalThoughts, "Updated thoughts")
    }

    func testOverallMoodsCanBeSavedAloneAndCleared() async throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v16-quarter-star-ratings-and-thoughts")
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO book (id, title, author, format, fileName, size, addedAt,
                    hardcoverMoods, personalRatingQuarterStars, personalThoughts)
                VALUES ('reviewed', 'Existing Book', 'Author', 'epub', 'reviewed.epub', 100, '2026-01-01 00:00:00',
                    '["Tense"]', 15, 'Worth revisiting.')
                """)
        }
        let migrated = try AppDatabase(queue)
        let existing = try await migrated.book(id: "reviewed")
        XCTAssertNil(existing?.personalMoods)
        XCTAssertEqual(existing?.personalRatingQuarterStars, 15)
        XCTAssertEqual(existing?.personalThoughts, "Worth revisiting.")

        try await migrated.savePersonalReview(quarterStars: nil, moods: [.reflective, .hopeful], thoughts: "", for: "reviewed")
        let moodsOnly = try await migrated.book(id: "reviewed")
        XCTAssertEqual(moodsOnly?.personalMoods, [.hopeful, .reflective])
        XCTAssertEqual(moodsOnly?.hardcoverMoods, ["Tense"])
        XCTAssertNil(moodsOnly?.personalRatingQuarterStars)
        XCTAssertNil(moodsOnly?.personalThoughts)

        try await migrated.savePersonalReview(quarterStars: 15, moods: [], thoughts: "Worth revisiting.", for: "reviewed")
        let cleared = try await migrated.book(id: "reviewed")
        XCTAssertNil(cleared?.personalMoods)
        XCTAssertEqual(cleared?.personalRatingQuarterStars, 15)
        XCTAssertEqual(cleared?.personalThoughts, "Worth revisiting.")
    }

    func testFinishingOneBookReturnsItsSavedReviewOnlyOnStatusChange() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        try await database.savePersonalReview(quarterStars: 15, moods: [], thoughts: "Worth revisiting.", for: book.id)

        let finished = try await database.setReadingStatus(.finished, for: [book.id])
        XCTAssertEqual(finished?.readingStatus, .finished)
        XCTAssertEqual(finished?.personalRatingQuarterStars, 15)
        XCTAssertEqual(finished?.personalThoughts, "Worth revisiting.")

        let alreadyFinished = try await database.setReadingStatus(.finished, for: [book.id])
        XCTAssertNil(alreadyFinished)

        let second = try await importer.importBook(from: fixture("sample", "epub"))
        try await database.setReadingStatus(.reading, for: [book.id])
        let bulkFinish = try await database.setReadingStatus(.finished, for: [book.id, second.id])
        XCTAssertNil(bulkFinish)
        let saved = try await database.allBooks()
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.allSatisfy { $0.readingStatus == .finished })
    }

    func testStartingToReadOnlyPromotesTBR() async throws {
        let book = try await importer.importBook(from: fixture("sample", "pdf"))
        try await database.markReadingIfTBR(id: book.id)
        let started = try await database.book(id: book.id)
        XCTAssertEqual(started?.readingStatus, .reading)

        for status in [ReadingStatus.finished, .dnf] {
            try await database.setReadingStatus(status, for: [book.id])
            try await database.markReadingIfTBR(id: book.id)
            let saved = try await database.book(id: book.id)
            XCTAssertEqual(saved?.readingStatus, status)
        }
    }

    // MARK: Helpers

    func testDetectsFormatsFromContentBeforeExtension() throws {
        let dir = FileManager.default.temporaryDirectory
        let pdfNamedEpub = dir.appendingPathComponent("mislabeled.epub")
        try Data("%PDF-1.7".utf8).write(to: pdfNamedEpub)
        XCTAssertEqual(BookImporter.detectFormat(of: pdfNamedEpub), .pdf)
        let unknown = dir.appendingPathComponent("Book.EPUB")
        try Data("??".utf8).write(to: unknown)
        XCTAssertEqual(BookImporter.detectFormat(of: unknown), .epub)
        XCTAssertEqual(BookImporter.title(fromFileName: "my_great-book.epub"), "my great book")
        XCTAssertEqual(BookImporter.title(fromFileName: ".pdf"), "Untitled")
    }

    func testJoiningAuthorsDeduplicatesCaseAndWhitespaceWhilePreservingOrder() {
        XCTAssertEqual(
            BookImporter.joinedAuthors([
                " Daniel Z. Lieberman ",
                "daniel  z.\nlieberman",
                "Michael E. Long",
                "MICHAEL E. LONG"
            ]),
            "Daniel Z. Lieberman, Michael E. Long"
        )
        XCTAssertEqual(BookImporter.joinedAuthors(["First Author", "Second Author"]),
                       "First Author, Second Author")
        XCTAssertEqual(BookImporter.joinedAuthors(["  ", "\n"]), "Unknown author")
    }

    func testJoiningAuthorsRemovesTrailingSemicolonDelimiters() {
        XCTAssertEqual(BookImporter.joinedAuthors(["Michelle Zauner;"]), "Michelle Zauner")
        XCTAssertEqual(BookImporter.joinedAuthors([" Michelle Zauner; ; \n"]), "Michelle Zauner")
    }

    func testJoiningAuthorsSeparatesSemicolonDelimitedNames() {
        XCTAssertEqual(
            BookImporter.joinedAuthors(["First Author; Second Author", "Third Author"]),
            "First Author, Second Author, Third Author"
        )
    }

    func testJoiningAuthorsDeduplicatesAcrossSemicolonDelimitedNames() {
        XCTAssertEqual(
            BookImporter.joinedAuthors(["Michelle Zauner; michelle  zauner", "MICHELLE ZAUNER"]),
            "Michelle Zauner"
        )
    }

    func testJoiningAuthorsPreservesLegitimateNamePunctuation() {
        XCTAssertEqual(
            BookImporter.joinedAuthors(["Martin Luther King, Jr.", "Mary O'Connor", "Jean-Paul Sartre"]),
            "Martin Luther King, Jr., Mary O'Connor, Jean-Paul Sartre"
        )
    }

    func testBookmarksAreOrderedAndDeletedWithTheirBook() async throws {
        let book = try await importer.importBook(from: fixture("sample", "epub"))
        for (id, progression) in [("late", 0.8), ("early", 0.2)] {
            try await database.addBookmark(Bookmark(id: id, bookId: book.id, locator: "{}", progression: progression, title: nil, createdAt: Date()))
        }
        var iterator = database.observeBookmarks(bookId: book.id).makeAsyncIterator()
        let ordered = try await iterator.next()
        XCTAssertEqual(ordered?.map(\.id), ["early", "late"])

        try await importer.delete(book)
        let count = try await database.writer.read { try Bookmark.fetchCount($0) }
        XCTAssertEqual(count, 0)
    }

    func testBookmarkMatchesThePageItWasMadeOn() throws {
        func locator(_ href: String, progression: Double?, position: Int? = nil) throws -> Locator {
            try XCTUnwrap(Locator(jsonString: #"{"href":"\#(href)","type":"text/html","locations":{\#(progression.map { "\"progression\":\($0)," } ?? "")"position":\#(position ?? 1)}}"#))
        }
        XCTAssertTrue(ReaderModel.isSamePlace(try locator("ch1.xhtml", progression: 0.25), try locator("ch1.xhtml", progression: 0.2504)))
        XCTAssertFalse(ReaderModel.isSamePlace(try locator("ch1.xhtml", progression: 0.25), try locator("ch1.xhtml", progression: 0.3)))
        XCTAssertFalse(ReaderModel.isSamePlace(try locator("ch1.xhtml", progression: 0.25), try locator("ch2.xhtml", progression: 0.25)))
        XCTAssertTrue(ReaderModel.isSamePlace(try locator("doc.pdf", progression: nil, position: 3), try locator("doc.pdf", progression: nil, position: 3)))
    }

    func testReactionsSaveMultipleChoicesAtOneSpotAndSortByReadingPosition() async throws {
        let book = try await importer.importBook(from: fixture("sample", "epub"))
        let early = #"{"href":"chapter-1.xhtml","type":"application/xhtml+xml","locations":{"totalProgression":0.2}}"#
        let sameSpot = #"{"title":"Chapter 1","locations":{"totalProgression":0.2},"type":"application/xhtml+xml","href":"chapter-1.xhtml"}"#
        let nearby = #"{"href":"chapter-1.xhtml","type":"application/xhtml+xml","locations":{"totalProgression":0.201}}"#
        let late = #"{"href":"chapter-3.xhtml","type":"application/xhtml+xml","locations":{"totalProgression":0.8}}"#
        try await database.addReactions([.tense], bookId: book.id, locator: late,
                                        progression: 0.8, locationTitle: "Chapter 3")
        try await database.addReactions([.lovedIt, .tense], bookId: book.id, locator: early,
                                        progression: 0.2, locationTitle: "Chapter 1")
        try await database.addReactions([.lovedIt, .surprised], bookId: book.id, locator: sameSpot,
                                        progression: 0.2, locationTitle: "Chapter 1")
        try await database.addReactions([.moved], bookId: book.id, locator: nearby,
                                        progression: 0.201, locationTitle: "Chapter 1")

        var iterator = database.observeReactions(bookId: book.id).makeAsyncIterator()
        let saved = try await iterator.next()
        let reactions = try XCTUnwrap(saved)
        XCTAssertEqual(reactions.map(\.locator), [early, early, sameSpot, sameSpot, nearby, late])
        let spots = ReactionSpot.group(reactions)
        XCTAssertEqual(spots.map(\.kinds), [[.lovedIt, .tense, .surprised], [.moved], [.tense]])
        XCTAssertEqual(spots.map(\.anchor.locator), [early, nearby, late])

        let firstSpot = try XCTUnwrap(spots.first)
        try await database.editReactions(at: firstSpot, selection: [.tense, .sad])
        let afterEdit = try await iterator.next()
        XCTAssertEqual(afterEdit?.map(\.kind), [.tense, .sad, .moved, .tense])
        XCTAssertEqual(afterEdit?.map(\.locator), [early, early, nearby, late])

        try await database.deleteReactions(at: firstSpot.anchor)
        let afterDelete = try await iterator.next()
        XCTAssertEqual(afterDelete?.map(\.locator), [nearby, late])

        try await importer.delete(book)
        let count = try await database.writer.read { try BookReaction.fetchCount($0) }
        XCTAssertEqual(count, 0)
    }

    func testEditingAndDeletingJournalEntriesPreservesOtherEntriesAndOrder() async throws {
        let book = try await importer.importBook(from: fixture("sample", "epub"))
        try await database.addJournalEntry(bookId: book.id, text: "First")
        try await database.addJournalEntry(bookId: book.id, text: "Second")
        var iterator = database.observeJournal(bookId: book.id).makeAsyncIterator()
        let initial = try await iterator.next()
        let entries = try XCTUnwrap(initial)
        XCTAssertEqual(entries.map(\.text), ["Second", "First"])
        let first = try XCTUnwrap(entries.last)

        try await database.updateJournalEntry(id: first.id, text: "  Revised first  ")
        let edited = try await iterator.next()
        XCTAssertEqual(edited?.map(\.id), entries.map(\.id))
        XCTAssertEqual(edited?.map(\.createdAt), entries.map(\.createdAt))
        XCTAssertEqual(edited?.map(\.text), ["Second", "Revised first"])

        try await database.deleteJournalEntry(id: first.id)
        let remaining = try await iterator.next()
        XCTAssertEqual(remaining?.map(\.text), ["Second"])
    }

    func testTapZones() {
        XCTAssertEqual(ReaderHostViewController.zone(for: 10, width: 400), .left)
        XCTAssertEqual(ReaderHostViewController.zone(for: 200, width: 400), .middle)
        XCTAssertEqual(ReaderHostViewController.zone(for: 390, width: 400), .right)
        // On narrow screens the edges stay at least 80pt wide.
        XCTAssertEqual(ReaderHostViewController.zone(for: 75, width: 200), .left)
    }

    func testSortsAndSearches() {
        func book(_ title: String, _ author: String, added: TimeInterval, opened: TimeInterval?, rating: Int? = nil) -> Book {
            Book(id: title, title: title, author: author, format: .epub, fileName: "", coverFileName: nil, size: 0,
                 addedAt: Date(timeIntervalSince1970: added), lastOpenedAt: opened.map(Date.init(timeIntervalSince1970:)),
                 locator: nil, progression: 0, personalRatingQuarterStars: rating)
        }
        let books = [
            book("beta", "Zed", added: 1, opened: 50, rating: 18),
            book("Alpha", "Amy", added: 3, opened: nil),
            book("gamma", "Amy", added: 2, opened: 10, rating: 19),
        ]
        XCTAssertEqual(books.sorted(by: .title).map(\.title), ["Alpha", "beta", "gamma"])
        XCTAssertEqual(books.sorted(by: .author).map(\.title), ["Alpha", "gamma", "beta"])
        XCTAssertEqual(books.sorted(by: .recent).map(\.title), ["beta", "gamma", "Alpha"])
        XCTAssertEqual(books.sorted(by: .added).map(\.title), ["Alpha", "gamma", "beta"])
        let tiedBook = book("delta", "Zed", added: 4, opened: nil, rating: 19)
        XCTAssertEqual((books + [tiedBook]).sorted(by: .rating).map(\.title), ["delta", "gamma", "beta", "Alpha"])
        XCTAssertEqual(books.matching("amy").map(\.title), ["Alpha", "gamma"])
        XCTAssertEqual(books.matching("  BET ").map(\.title), ["beta"])
    }
}
