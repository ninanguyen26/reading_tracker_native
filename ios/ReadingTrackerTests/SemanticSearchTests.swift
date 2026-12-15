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

    func testSourceTextCombinesLabeledSegments() {
        let text = BookEmbedding.sourceText(for: book(
            description: "A cozy coffee shop.",
            genres: [.fantasy],
            moods: ["hopeful", "relaxing"],
            warnings: ["grief"]))
        XCTAssertEqual(text, """
            A cozy coffee shop.
            Genres: Fantasy
            Moods: hopeful, relaxing
            Content warnings: grief
            """)
    }

    func testWeightedSegmentsWeightTagsAboveDescription() {
        let segments = BookEmbedding.weightedSegments(for: book(
            description: "A cozy coffee shop.", genres: [.fantasy],
            moods: ["tense"], warnings: ["grief"]))
        XCTAssertEqual(segments.map(\.weight),
                       [1, BookEmbedding.tagWeight, BookEmbedding.tagWeight,
                        BookEmbedding.warningWeight])
    }

    func testSourceTextNilWhenNothingToEmbed() {
        XCTAssertNil(BookEmbedding.sourceText(for: book()))
        XCTAssertNil(BookEmbedding.sourceText(for: book(description: "   ")))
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

    func testRankOrdersBySimilarityAndAppliesFloor() {
        let close = book(id: "close")
        let far = book(id: "far")
        let ranked = BookEmbedding.rank(
            queryVector: [1, 0],
            candidates: [(far, [0, 1]), (close, [0.9, 0.1])],
            floor: 0.35)
        XCTAssertEqual(ranked.map(\.id), ["close"])
    }

    func testRankExcludesTitleAuthorMatches() {
        let shown = book(id: "shown")
        let other = book(id: "other")
        let ranked = BookEmbedding.rank(
            queryVector: [1, 0],
            candidates: [(shown, [1, 0]), (other, [0.8, 0.2])],
            excluding: ["shown"],
            floor: 0.35)
        XCTAssertEqual(ranked.map(\.id), ["other"])
    }

    func testRankCapsResults() {
        let candidates = (0..<30).map { (book: book(id: "\($0)"), vector: [Float(1), Float(0)]) }
        let ranked = BookEmbedding.rank(queryVector: [1, 0], candidates: candidates,
                                        floor: 0.35, limit: 20)
        XCTAssertEqual(ranked.count, 20)
    }
}
