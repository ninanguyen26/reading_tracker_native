import XCTest
@testable import ReadingTracker

final class SemanticSearchTests: XCTestCase {
    private func book(id: String = UUID().uuidString,
                      description: String? = nil,
                      genres: [BookGenre] = [],
                      moods: [String]? = nil,
                      warnings: [String]? = nil) -> Book {
        var book = Book(id: id, title: "Title \(id)", author: "Author",
                        format: .physical, fileName: "", size: 0,
                        addedAt: Date(), progression: 0)
        book.description = description
        book.genres = genres
        book.hardcoverMoods = moods
        book.hardcoverContentWarnings = warnings
        return book
    }

    func testSegmentsSplitDescriptionAndLabels() {
        var tagged = book(
            description: "One. Two. Three.",
            genres: [.fantasy],
            moods: ["hopeful"],
            warnings: ["grief"])
        tagged.tags = ["Time Travel"]
        let segments = BookEmbedding.segments(for: tagged)
        XCTAssertEqual(segments.map(\.key),
                       ["description0", "description1", "genres", "moods",
                        "tags", "warnings"])
        XCTAssertEqual(segments[0].text, "One. Two.")
        XCTAssertEqual(segments[4].text, "Tags: Time Travel")
    }

    func testSegmentsEmptyWhenNothingToEmbed() {
        XCTAssertTrue(BookEmbedding.segments(for: book()).isEmpty)
        XCTAssertTrue(BookEmbedding.segments(for: book(description: "   ")).isEmpty)
    }

    func testSourceHashChangesWithText() {
        XCTAssertEqual(BookEmbedding.sourceHash(of: "a"),
                       BookEmbedding.sourceHash(of: "a"))
        XCTAssertNotEqual(BookEmbedding.sourceHash(of: "a"),
                          BookEmbedding.sourceHash(of: "b"))
    }

    func testVectorEncodeDecodeRoundTrip() {
        let vector: [Float] = [0.1, -0.2, 0.3]
        XCTAssertEqual(BookEmbedding.decode(BookEmbedding.encode(vector)), vector)
    }

    func testExactTagMatchesSingleWordOnly() {
        let tagged = book(id: "tagged", moods: ["tense", "dark"])
        let genre = book(id: "genre", genres: [.horror])
        let described = book(id: "described", description: "A tense standoff.")
        let books = [tagged, genre, described]
        XCTAssertEqual(BookEmbedding.exactTagMatches(query: "Tense", in: books).map(\.id),
                       ["tagged"])
        XCTAssertEqual(BookEmbedding.exactTagMatches(query: "horror", in: books).map(\.id),
                       ["genre"])
        XCTAssertTrue(BookEmbedding.exactTagMatches(query: "tense dark", in: books).isEmpty)
        var timeTravel = book(id: "tt")
        timeTravel.tags = ["Time Travel"]
        XCTAssertEqual(BookEmbedding.exactTagMatches(query: "time travel", in: [timeTravel]).map(\.id),
                       ["tt"])
    }

    func testRankOrdersBySimilarityAndAppliesFloor() {
        let close = book(id: "close")
        let far = book(id: "far")
        let ranked = BookEmbedding.rank(
            queryVector: [1, 0],
            candidates: [(far, [.init(segment: "a", vector: [0, 1])]),
                         (close, [.init(segment: "a", vector: [0, 1]),
                                  .init(segment: "b", vector: [0.9, 0.1])])],
            floor: 0.35)
        XCTAssertEqual(ranked.map(\.id), ["close"])
    }

    func testRankExcludesTitleAuthorMatches() {
        let shown = book(id: "shown")
        let other = book(id: "other")
        let ranked = BookEmbedding.rank(
            queryVector: [1, 0],
            candidates: [(shown, [.init(segment: "a", vector: [1, 0])]),
                         (other, [.init(segment: "a", vector: [0.8, 0.2])])],
            excluding: ["shown"],
            floor: 0.35)
        XCTAssertEqual(ranked.map(\.id), ["other"])
    }

    func testRankRelativeCutoffDropsCliffTail() {
        let top = book(id: "top")
        let tail = book(id: "tail")
        let ranked = BookEmbedding.rank(
            queryVector: [1, 0],
            candidates: [(top, [.init(segment: "a", vector: [1, 0])]),
                         (tail, [.init(segment: "a", vector: [0.8, 0.6])])],
            floor: 0.35)
        XCTAssertEqual(ranked.map(\.id), ["top"])
    }

    func testRankCapsResults() {
        let candidates = (0..<30).map {
            (book: book(id: "\($0)"),
             vectors: [BookEmbedding.SegmentVector(segment: "a", vector: [1, 0])])
        }
        let ranked = BookEmbedding.rank(queryVector: [1, 0], candidates: candidates,
                                        floor: 0.35, limit: 20)
        XCTAssertEqual(ranked.count, 20)
    }
}
