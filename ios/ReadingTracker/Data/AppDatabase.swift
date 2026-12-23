import Foundation
import GRDB

/// How a reading interval was consumed: read on screen/page, or listened
/// to via voice-read. Listening counts toward time stats but not pace.
enum ReadingIntervalKind: String, Codable, DatabaseValueConvertible, Sendable {
    case reading, listened
}

struct ReadingTotals: Decodable, FetchableRecord, Sendable {
    let booksRead: Int
    let pagesRead: Double?
    let readingSeconds: TimeInterval
    let listeningSeconds: TimeInterval
    let averageFinishSeconds: TimeInterval?
}

struct AuthorReadingTime: Decodable, FetchableRecord, Sendable {
    let author: String
    let seconds: TimeInterval
}

struct ReadingActivity: Decodable, FetchableRecord, Sendable {
    let totalSeconds: Double
    let sessions: Int
    let measuredSeconds: Double
    let progressAdvanced: Double

    var averageSessionSeconds: Double? {
        sessions > 0 ? totalSeconds / Double(sessions) : nil
    }

    func pagesPerMinute(pageCount: Int?) -> Double? {
        guard let pageCount, pageCount > 0, measuredSeconds > 0, progressAdvanced > 0 else { return nil }
        return progressAdvanced * Double(pageCount) / (measuredSeconds / 60)
    }
}

/// Pace inputs for the Continue Reading widget's time-left estimate.
struct ReadingPaceStats: Decodable, FetchableRecord, Sendable {
    /// Seconds in this book with measured progress.
    let bookMeasuredSeconds: Double
    /// Fraction of this book covered in that time.
    let bookProgress: Double
    /// Pages covered across all books with a known page count.
    let overallPages: Double
    /// Seconds those pages took.
    let overallMeasuredSeconds: Double
}

enum ReadingTimeOfDay: String, CaseIterable, Sendable {
    case morning, afternoon, evening, night

    init(hour: Int) {
        switch hour {
        case 6..<12: self = .morning
        case 12..<18: self = .afternoon
        case 18..<22: self = .evening
        default: self = .night
        }
    }

    var title: String { rawValue.capitalized }
}

struct ReadingTimeOfDayStats: Sendable {
    struct Session: Sendable {
        var start: Date
        var seconds: TimeInterval
    }

    var readingSeconds: [ReadingTimeOfDay: TimeInterval] = [:]
    var sessionStarts: [ReadingTimeOfDay: Int] = [:]
    var longestSession: Session?

    mutating func include(_ session: Session, in period: DateInterval, calendar: Calendar) {
        guard session.start >= period.start, session.start < period.end else { return }
        let time = ReadingTimeOfDay(hour: calendar.component(.hour, from: session.start))
        sessionStarts[time, default: 0] += 1
        if let longestSession,
           longestSession.seconds > session.seconds ||
               (longestSession.seconds == session.seconds && longestSession.start <= session.start) {
            return
        }
        longestSession = session
    }
}

/// The library database (SQLite via GRDB).
final class AppDatabase: Sendable {
    let writer: any DatabaseWriter

    init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "book") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("author", .text).notNull()
                t.column("format", .text).notNull()
                t.column("fileName", .text).notNull()
                t.column("coverFileName", .text)
                t.column("size", .integer).notNull()
                t.column("addedAt", .datetime).notNull().indexed()
                t.column("lastOpenedAt", .datetime)
                t.column("locator", .text)
                t.column("progression", .double).notNull().defaults(to: 0)
            }
        }
        migrator.registerMigration("v2-bookmarks") { db in
            try db.create(table: "bookmark") { t in
                t.primaryKey("id", .text)
                t.column("bookId", .text).notNull().indexed()
                    .references("book", onDelete: .cascade)
                t.column("locator", .text).notNull()
                t.column("progression", .double).notNull()
                t.column("title", .text)
                t.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v3-embedded-metadata") { db in
            try db.alter(table: "book") { t in
                t.add(column: "description", .text)
                t.add(column: "series", .text).notNull().defaults(to: "[]")
                t.add(column: "subjects", .text).notNull().defaults(to: "[]")
                t.add(column: "languages", .text).notNull().defaults(to: "[]")
            }
        }
        migrator.registerMigration("v4-highlights") { db in
            try db.create(table: "highlight") { t in
                t.primaryKey("id", .text)
                t.column("bookId", .text).notNull().indexed()
                    .references("book", onDelete: .cascade)
                t.column("locator", .text).notNull()
                t.column("text", .text).notNull()
                t.column("color", .text).notNull()
                t.column("note", .text).notNull().defaults(to: "")
                t.column("progression", .double).notNull()
                t.column("chapter", .text)
                t.column("pdfRects", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v5-open-library") { db in
            try db.alter(table: "book") { t in
                t.add(column: "isbn", .text)
                t.add(column: "openLibraryWorkKey", .text)
                t.add(column: "openLibraryEditionKey", .text)
                t.add(column: "openLibraryFields", .text).notNull().defaults(to: "{}")
            }
        }
        migrator.registerMigration("v6-book-genres") { db in
            try db.alter(table: "book") { t in
                t.add(column: "genre", .text)
                t.add(column: "secondaryGenres", .text).notNull().defaults(to: "[]")
                t.add(column: "genreSource", .text)
            }
        }
        migrator.registerMigration("v7-page-counts") { db in
            try db.alter(table: "book") { t in
                t.add(column: "pageCount", .integer)
                t.add(column: "pageCountSource", .text)
                t.add(column: "pageCountEditionKey", .text)
            }
        }
        migrator.registerMigration("v8-shelves") { db in
            try db.create(table: "shelf") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "bookShelf") { t in
                t.column("bookId", .text).notNull().references("book", onDelete: .cascade)
                t.column("shelfId", .text).notNull().indexed().references("shelf", onDelete: .cascade)
                t.primaryKey(["bookId", "shelfId"])
            }
        }
        migrator.registerMigration("v9-hardcover") { db in
            try db.alter(table: "book") { t in
                t.add(column: "hardcoverBookID", .integer)
                t.add(column: "hardcoverGenres", .text).notNull().defaults(to: "[]")
                t.add(column: "hardcoverFields", .text).notNull().defaults(to: "{}")
            }
        }
        migrator.registerMigration("v10-genre-list") { db in
            try db.alter(table: "book") { t in
                t.add(column: "genres", .text).notNull().defaults(to: "[]")
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, genre, secondaryGenres FROM book
                WHERE genre IS NOT NULL OR secondaryGenres <> '[]'
                """)
            let decoder = JSONDecoder()
            let encoder = JSONEncoder()
            for row in rows {
                let id: String = row["id"]
                let genre: String? = row["genre"]
                let secondary: String = row["secondaryGenres"]
                let saved = try decoder.decode([String].self, from: Data(secondary.utf8))
                let selected = Set([genre].compactMap { $0 } + saved)
                let genres = BookGenre.allCases.filter { selected.contains($0.rawValue) }
                let json = String(decoding: try encoder.encode(genres), as: UTF8.self)
                try db.execute(sql: "UPDATE book SET genres = ? WHERE id = ?", arguments: [json, id])
            }
            try db.execute(sql: "ALTER TABLE book DROP COLUMN genre")
            try db.execute(sql: "ALTER TABLE book DROP COLUMN secondaryGenres")
        }
        migrator.registerMigration("v11-hardcover-reading-tags") { db in
            try db.alter(table: "book") { t in
                t.add(column: "hardcoverMoods", .text)
                t.add(column: "hardcoverContentWarnings", .text)
            }
        }
        migrator.registerMigration("v12-hardcover-rating") { db in
            try db.alter(table: "book") { t in
                t.add(column: "hardcoverRating", .double)
                t.add(column: "hardcoverRatingsCount", .integer)
            }
        }
        migrator.registerMigration("v13-reading-status") { db in
            try db.alter(table: "book") { t in
                t.add(column: "readingStatus", .text).notNull().defaults(to: ReadingStatus.tbr.rawValue)
            }
        }
        migrator.registerMigration("v14-publication-years") { db in
            try db.alter(table: "book") { t in
                t.add(column: "embeddedEditionYear", .integer)
                t.add(column: "didReadEmbeddedEditionYear", .boolean).notNull().defaults(to: false)
                t.add(column: "hardcoverPublicationYears", .text)
            }
        }
        migrator.registerMigration("v15-personal-reading") { db in
            try db.alter(table: "book") { t in
                t.add(column: "personalRating", .integer).check { (1...5).contains($0) }
            }
            try db.create(table: JournalEntry.databaseTableName) { t in
                t.primaryKey("id", .text)
                t.column("bookId", .text).notNull().indexed().references("book", onDelete: .cascade)
                t.column("text", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v16-quarter-star-ratings-and-thoughts") { db in
            try db.alter(table: "book") { t in
                t.add(column: "personalRatingQuarterStars", .integer).check { (1...20).contains($0) }
                t.add(column: "personalThoughts", .text)
            }
            try db.execute(sql: "UPDATE book SET personalRatingQuarterStars = personalRating * 4")
            try db.alter(table: "book") { $0.drop(column: "personalRating") }
        }
        migrator.registerMigration("v17-personal-moods") { db in
            try db.alter(table: "book") { $0.add(column: "personalMoods", .text) }
        }
        migrator.registerMigration("v18-book-reactions") { db in
            try db.create(table: BookReaction.databaseTableName) { t in
                t.primaryKey("id", .text)
                t.column("bookId", .text).notNull().indexed().references("book", onDelete: .cascade)
                t.column("kind", .text).notNull()
                t.column("locator", .text).notNull()
                t.column("progression", .double).notNull()
                t.column("locationTitle", .text)
                t.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v19-wishlist") { db in
            try db.create(table: "wishlist") { t in
                t.primaryKey("id", .integer)
                t.column("book", .blob).notNull()
                t.column("savedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v20-reading-start-date") { db in
            try db.alter(table: "book") { t in
                t.add(column: "startedReadingAt", .datetime)
            }
        }
        migrator.registerMigration("v21-reading-intervals") { db in
            try db.create(table: "readingInterval") { t in
                t.column("bookId", .text).notNull().references("book", onDelete: .cascade)
                t.column("startedAt", .double).notNull()
                t.column("endedAt", .double).notNull()
                t.primaryKey(["bookId", "endedAt"])
            }
        }
        migrator.registerMigration("v22-reading-activity") { db in
            try db.alter(table: "book") { $0.add(column: "finishedReadingAt", .datetime) }
            try db.alter(table: "readingInterval") { t in
                t.add(column: "sessionId", .text)
                t.add(column: "progressAdvanced", .double)
            }
        }
        migrator.registerMigration("v23-personal-rating-date") { db in
            try db.alter(table: "book") { $0.add(column: "personalRatingUpdatedAt", .datetime) }
        }
        migrator.registerMigration("v24-did-not-finish-date") { db in
            try db.alter(table: "book") { $0.add(column: "didNotFinishAt", .datetime) }
        }
        migrator.registerMigration("v25-tags") { db in
            try db.alter(table: "book") { $0.add(column: "tags", .text).notNull().defaults(to: "[]") }
        }
        migrator.registerMigration("v26-normalize-unknown-author") { db in
            try db.execute(sql: "UPDATE book SET author = '' WHERE author = 'Unknown author'")
        }
        migrator.registerMigration("v27-file-hash") { db in
            try db.alter(table: "book") { $0.add(column: "fileHash", .text) }
        }
        migrator.registerMigration("v28-publisher") { db in
            try db.alter(table: "book") { $0.add(column: "publisher", .text) }
        }
        migrator.registerMigration("v29-google-books-fields") { db in
            try db.alter(table: "book") { $0.add(column: "googleBooksFields", .text).notNull().defaults(to: "{}") }
        }
        migrator.registerMigration("v30-community-ratings") { db in
            try db.alter(table: "book") {
                $0.add(column: "openLibraryRating", .double)
                $0.add(column: "openLibraryRatingsCount", .integer)
                $0.add(column: "googleBooksRating", .double)
                $0.add(column: "googleBooksRatingsCount", .integer)
                $0.add(column: "communityRatingsUpdatedAt", .datetime)
            }
        }
        migrator.registerMigration("v31-book-embedding") { db in
            try db.create(table: "bookEmbedding") { t in
                t.column("bookId", .text).primaryKey()
                    .references("book", onDelete: .cascade)
                t.column("vector", .blob).notNull()
                t.column("sourceHash", .text).notNull()
                t.column("modelVersion", .integer).notNull()
            }
        }
        migrator.registerMigration("v32-book-embedding-segments") { db in
            // Per-segment vectors replace the averaged document vector;
            // old rows are invalid under the new recipe, so recreate.
            try db.drop(table: "bookEmbedding")
            try db.create(table: "bookEmbedding") { t in
                t.column("bookId", .text).notNull()
                    .references("book", onDelete: .cascade)
                t.column("segment", .text).notNull()
                t.column("vector", .blob).notNull()
                t.column("sourceHash", .text).notNull()
                t.column("modelVersion", .integer).notNull()
                t.primaryKey(["bookId", "segment"])
            }
        }
        migrator.registerMigration("v33-subtitle") { db in
            try db.alter(table: "book") { $0.add(column: "subtitle", .text) }
            // Split existing "Title: Subtitle" into the two fields.
            let rows = try Row.fetchAll(db, sql: "SELECT id, title FROM book")
            for row in rows {
                let (title, subtitle) = BookTitle.split(row["title"])
                if let subtitle {
                    try db.execute(sql: "UPDATE book SET title = ?, subtitle = ? WHERE id = ?",
                                   arguments: [title, subtitle, row["id"] as String])
                }
            }
        }
        migrator.registerMigration("v34-hardcover-rematch") { db in
            // Books recorded as Hardcover no-match under exact-title
            // matching get one retry under main-title matching.
            try db.execute(sql: """
                UPDATE book SET hardcoverMoods = NULL, hardcoverContentWarnings = NULL,
                    hardcoverRatingsCount = NULL
                WHERE hardcoverBookID IS NULL AND hardcoverRatingsCount = 0
                """)
        }
        migrator.registerMigration("v35-hardcover-rematch-all") { db in
            // v34 only reset one guessed record shape. Reset every book
            // with no Hardcover match, whatever its stored sentinel.
            try db.execute(sql: """
                UPDATE book SET hardcoverMoods = NULL, hardcoverContentWarnings = NULL,
                    hardcoverRatingsCount = NULL
                WHERE hardcoverBookID IS NULL
                """)
        }
        migrator.registerMigration("v36-hardcover-refresh-all") { db in
            // Existing records can look complete while holding a stale or
            // wrong match from exact-title era. Refresh every book once.
            try db.execute(sql: """
                UPDATE book SET hardcoverMoods = NULL, hardcoverContentWarnings = NULL,
                    hardcoverRatingsCount = NULL
                """)
        }
        migrator.registerMigration("v37-voice-read") { db in
            try db.alter(table: "book") { $0.add(column: "voiceReadVoice", .text) }
            try db.alter(table: "readingInterval") {
                $0.add(column: "kind", .text).notNull()
                    .defaults(to: ReadingIntervalKind.reading.rawValue)
            }
        }
        return migrator
    }

    /// The database stored in Application Support, which iOS never clears.
    static func onDisk(directory: URL) throws -> AppDatabase {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("library.sqlite").path)
        return try AppDatabase(queue)
    }

    static func inMemory() throws -> AppDatabase {
        try AppDatabase(DatabaseQueue())
    }

    // MARK: Books

    func saveEmbeddedPublicationYear(id: String, year: Int?, isbn: String? = nil) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id), !book.didReadEmbeddedEditionYear else { return }
            book.embeddedEditionYear = year
            book.didReadEmbeddedEditionYear = true
            if book.isbn == nil, let isbn {
                book.isbn = isbn
                if book.hardcoverPublicationYears?.release == nil {
                    book.hardcoverPublicationYears = nil
                }
            }
            try book.update(db)
        }
    }

    func insert(_ book: Book) async throws {
        try await writer.write { try book.insert($0) }
    }

    /// Returns the inserted book and any existing library book that appears to be a duplicate,
    /// so the caller can prompt the user to merge or keep both.
    func insertImportedBook(_ imported: Book) async throws -> (Book, duplicate: Book?) {
        try await writer.write { db in
            var book = imported

            // Detect duplicate by file hash first, then by ISBN, then by title+author.
            var duplicate: Book? = nil
            if let hash = book.fileHash {
                duplicate = try Book.filter(sql: "fileHash = ?", arguments: [hash]).fetchOne(db)
            }
            if duplicate == nil, let isbn = OpenLibraryISBN.equivalenceKey(book.isbn) {
                let candidates = try Book.filter(sql: "isbn IS NOT NULL").fetchAll(db)
                duplicate = candidates.first(where: { OpenLibraryISBN.equivalenceKey($0.isbn) == isbn })
            }
            if duplicate == nil {
                let title = BookTitle.normalizedMainTitle(book.title)
                let author = BookTitle.normalized(book.author)
                if !title.isEmpty && !author.isEmpty {
                    duplicate = try Book.fetchAll(db).first {
                        $0.id != book.id &&
                        BookTitle.normalizedMainTitle($0.title) == title &&
                        BookTitle.normalized($0.author) == author
                    }
                }
            }

            var wishlistID: Int?
            if book.hardcoverBookID == nil, let isbn = OpenLibraryISBN.equivalenceKey(book.isbn),
               let wishlist = try? Self.wishlistBooks(in: db) {
                let matches = wishlist.filter { $0.matchesISBN(isbn) }
                if matches.count == 1 {
                    wishlistID = matches[0].id
                    book.hardcoverBookID = wishlistID
                }
            }
            try book.insert(db)
            if let wishlistID {
                try Self.removeWishlistBook(wishlistID, in: db)
            }
            return (book, duplicate)
        }
    }

    /// Merges `imported` into `existing`: updates the existing book's file and fills missing metadata,
    /// then deletes the imported book record. File cleanup is the caller's responsibility.
    func mergeImportedDuplicate(imported: Book, into existing: Book) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: existing.id) else { return }
            book.fileName = imported.fileName
            book.coverFileName = imported.coverFileName ?? book.coverFileName
            book.format = imported.format
            book.size = imported.size
            book.fileHash = imported.fileHash
            if book.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { book.title = imported.title }
            if book.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { book.author = imported.author }
            if book.description == nil { book.description = imported.description }
            if book.series.isEmpty { book.series = imported.series }
            if book.subjects.isEmpty { book.subjects = imported.subjects }
            if book.languages.isEmpty { book.languages = imported.languages }
            if book.isbn == nil { book.isbn = imported.isbn }
            if book.embeddedEditionYear == nil {
                book.embeddedEditionYear = imported.embeddedEditionYear
                book.didReadEmbeddedEditionYear = imported.didReadEmbeddedEditionYear
            }
            if book.pageCount == nil {
                book.pageCount = imported.pageCount
                book.pageCountSource = imported.pageCountSource
            }
            try book.update(db)
            _ = try Book.deleteOne(db, key: imported.id)
        }
    }

    func book(id: String) async throws -> Book? {
        try await writer.read { try Book.fetchOne($0, key: id) }
    }

    func allBooks() async throws -> [Book] {
        try await writer.read { try Book.fetchAll($0) }
    }

    func setCoverFileName(id: String, coverFileName: String?) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { return }
            book.coverFileName = coverFileName
            try book.update(db)
        }
    }

    func deleteBook(id: String) async throws {
        _ = try await writer.write { try Book.deleteOne($0, key: id) }
    }

    func markOpened(id: String, at date: Date = Date()) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE book SET lastOpenedAt = ? WHERE id = ?", arguments: [date, id])
        }
    }

    func setVoiceReadVoice(id: String, voice: String?) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE book SET voiceReadVoice = ? WHERE id = ?",
                           arguments: [voice, id])
        }
    }

    func recordReading(id: String, from start: Date, to end: Date,
                       sessionID: String? = nil, progressAdvanced: Double? = nil,
                       kind: ReadingIntervalKind = .reading) async throws {
        guard end > start else { return }
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO readingInterval (bookId, startedAt, endedAt, sessionId, progressAdvanced, kind)
                SELECT id, ?, ?, ?, ?, ? FROM book WHERE id = ?
                ON CONFLICT(bookId, endedAt) DO NOTHING
                """, arguments: [start.timeIntervalSince1970, end.timeIntervalSince1970,
                                  sessionID, progressAdvanced, kind, id])
        }
    }

    /// Logs a timed physical-book session as reading intervals (one per
    /// unpaused segment, sharing a session ID), so it counts in the same
    /// stats as ebook reading. `progressAdvanced` is split across segments
    /// in proportion to their duration. Returns the saved book when the
    /// session marks it finished.
    @discardableResult
    func logPhysicalReadingSession(id: String, segments: [(start: Date, end: Date)],
                                   progressAdvanced: Double, progression: Double,
                                   finished: Bool) async throws -> Book? {
        let segments = segments.filter { $0.end > $0.start }
        guard let first = segments.first, let last = segments.last else { return nil }
        let totalSeconds = segments.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        let sessionID = UUID().uuidString
        return try await writer.write { db in
            for segment in segments {
                let share = totalSeconds > 0
                    ? progressAdvanced * segment.end.timeIntervalSince(segment.start) / totalSeconds
                    : 0
                try db.execute(sql: """
                    INSERT INTO readingInterval (bookId, startedAt, endedAt, sessionId, progressAdvanced, kind)
                    SELECT id, ?, ?, ?, ?, ? FROM book WHERE id = ?
                    ON CONFLICT(bookId, endedAt) DO NOTHING
                    """, arguments: [segment.start.timeIntervalSince1970, segment.end.timeIntervalSince1970,
                                      sessionID, share, ReadingIntervalKind.reading, id])
            }
            try db.execute(sql: """
                UPDATE book SET progression = ?, lastOpenedAt = ?,
                    readingStatus = CASE WHEN ? THEN ?
                                         WHEN readingStatus IN (?, ?) THEN ?
                                         ELSE readingStatus END,
                    startedReadingAt = COALESCE(startedReadingAt, ?),
                    finishedReadingAt = CASE WHEN ? THEN ? ELSE finishedReadingAt END,
                    didNotFinishAt = CASE WHEN ? OR readingStatus IN (?, ?) THEN NULL
                                          ELSE didNotFinishAt END
                WHERE id = ?
                """, arguments: [min(max(progression, 0), 1), last.end,
                                  finished, ReadingStatus.finished,
                                  ReadingStatus.tbr, ReadingStatus.dnf, ReadingStatus.reading,
                                  first.start,
                                  finished, last.end,
                                  finished, ReadingStatus.tbr, ReadingStatus.dnf,
                                  id])
            guard finished, db.changesCount > 0 else { return nil }
            return try Book.fetchOne(db, key: id)
        }
    }

    func observeReadingActivity(id: String) -> AsyncValueObservation<ReadingActivity> {
        ValueObservation.tracking { db in
            // Adjacent checkpoints recorded before session IDs were introduced belonged to one session.
            try ReadingActivity.fetchAll(db, sql: """
                WITH intervals AS (
                    SELECT *, LAG(endedAt) OVER (ORDER BY endedAt) AS previousEnd,
                              LAG(sessionId) OVER (ORDER BY endedAt) AS previousSession
                    FROM readingInterval WHERE bookId = ?
                )
                SELECT COALESCE(SUM(endedAt - startedAt), 0) AS totalSeconds,
                       COUNT(DISTINCT sessionId) + COUNT(CASE
                           WHEN sessionId IS NULL AND
                                (previousEnd IS NULL OR previousSession IS NOT NULL OR startedAt > previousEnd)
                           THEN 1 END) AS sessions,
                       COALESCE(SUM(CASE WHEN kind = 'reading' AND progressAdvanced IS NOT NULL
                                         THEN endedAt - startedAt END), 0)
                           AS measuredSeconds,
                       COALESCE(SUM(CASE WHEN kind = 'reading' THEN progressAdvanced END), 0)
                           AS progressAdvanced
                FROM intervals
                """, arguments: [id])[0]
        }
        .values(in: writer)
    }

    func readingPaceStats(bookId: String) async throws -> ReadingPaceStats {
        try await writer.read { db in
            try ReadingPaceStats.fetchAll(db, sql: """
                SELECT
                  COALESCE(SUM(CASE WHEN readingInterval.bookId = ? AND kind = 'reading'
                                         AND progressAdvanced IS NOT NULL
                                    THEN endedAt - startedAt END), 0) AS bookMeasuredSeconds,
                  COALESCE(SUM(CASE WHEN readingInterval.bookId = ? AND kind = 'reading'
                                    THEN progressAdvanced END), 0) AS bookProgress,
                  COALESCE(SUM(CASE WHEN pageCount > 0 AND kind = 'reading'
                                         AND progressAdvanced IS NOT NULL
                                    THEN pageCount * progressAdvanced END), 0) AS overallPages,
                  COALESCE(SUM(CASE WHEN pageCount > 0 AND kind = 'reading'
                                         AND progressAdvanced IS NOT NULL
                                    THEN endedAt - startedAt END), 0) AS overallMeasuredSeconds
                FROM readingInterval JOIN book ON book.id = readingInterval.bookId
                WHERE endedAt > startedAt
                """, arguments: [bookId, bookId])[0]
        }
    }

    func observeReadingTotals(in interval: DateInterval?, status: ReadingStatus? = nil) -> AsyncValueObservation<ReadingTotals> {
        ValueObservation.tracking { db in
            try ReadingTotals.fetchAll(db, sql: """
                WITH period AS (SELECT ? AS startSeconds, ? AS endSeconds, ? AS startDate, ? AS endDate,
                                       ? AS selectedStatus),
                reading AS (
                    SELECT min(endedAt, coalesce(endSeconds, endedAt))
                           - max(startedAt, coalesce(startSeconds, startedAt)) AS seconds,
                           endedAt - startedAt AS intervalSeconds, progressAdvanced, pageCount, kind
                    FROM readingInterval JOIN book ON book.id = readingInterval.bookId CROSS JOIN period
                    WHERE endedAt > startedAt
                        AND (selectedStatus IS NULL OR book.readingStatus = selectedStatus)
                        AND (startSeconds IS NULL OR (startedAt < endSeconds AND endedAt > startSeconds))
                ), completed AS (
                    SELECT COUNT(*) AS booksRead,
                           AVG(CASE WHEN startedReadingAt <= finishedReadingAt
                               THEN round((julianday(finishedReadingAt) - julianday(startedReadingAt)) * 86400)
                           END) AS averageFinishSeconds
                    FROM book CROSS JOIN period WHERE readingStatus = ?
                        AND (startDate IS NULL OR (finishedReadingAt >= startDate AND finishedReadingAt < endDate))
                )
                SELECT (SELECT booksRead FROM completed) AS booksRead,
                       SUM(CASE WHEN kind = 'reading' AND pageCount > 0 THEN pageCount * progressAdvanced * seconds / intervalSeconds END) AS pagesRead,
                       coalesce(SUM(CASE WHEN kind = 'reading' THEN seconds END), 0) AS readingSeconds,
                       coalesce(SUM(CASE WHEN kind = 'listened' THEN seconds END), 0) AS listeningSeconds,
                       (SELECT averageFinishSeconds FROM completed) AS averageFinishSeconds
                FROM reading
                """, arguments: [interval?.start.timeIntervalSince1970, interval?.end.timeIntervalSince1970,
                                  interval?.start, interval?.end, status, ReadingStatus.finished])[0]
        }
        .values(in: writer)
    }

    /// Author with the most reading-session time inside the interval, across
    /// every book regardless of status. Intervals crossing the period edges
    /// are clipped, matching `observeReadingTotals`.
    func observeMostTimeAuthor(in interval: DateInterval) -> AsyncValueObservation<AuthorReadingTime?> {
        ValueObservation.tracking { db in
            try AuthorReadingTime.fetchOne(db, sql: """
                SELECT trim(book.author) AS author,
                       SUM(min(readingInterval.endedAt, ?) - max(readingInterval.startedAt, ?)) AS seconds
                FROM readingInterval JOIN book ON book.id = readingInterval.bookId
                WHERE readingInterval.endedAt > readingInterval.startedAt
                    AND readingInterval.startedAt < ? AND readingInterval.endedAt > ?
                    AND trim(book.author) <> ''
                GROUP BY trim(book.author)
                HAVING seconds > 0
                ORDER BY seconds DESC, author ASC
                LIMIT 1
                """, arguments: [interval.end.timeIntervalSince1970, interval.start.timeIntervalSince1970,
                                  interval.end.timeIntervalSince1970, interval.start.timeIntervalSince1970])
        }
        .values(in: writer)
    }

    func observeTotalReadingTime(id: String) -> AsyncValueObservation<Double> {
        ValueObservation.tracking { db in
            try Double.fetchOne(db, sql: """
                SELECT COALESCE(SUM(endedAt - startedAt), 0)
                FROM readingInterval
                WHERE bookId = ?
                """, arguments: [id]) ?? 0
        }
        .values(in: writer)
    }

    func observeDailyMostReadBooks(in interval: DateInterval, calendar: Calendar, status: ReadingStatus? = nil)
        -> AsyncValueObservation<[Date: String]> {
        ValueObservation.tracking { db in
            try Self.dailyReadingSeconds(db, in: interval, calendar: calendar, status: status)
                .compactMapValues { secondsByBook in
                secondsByBook.max { first, second in
                    if first.value == second.value { return first.key > second.key }
                    return first.value < second.value
                }?.key
            }
        }
        .values(in: writer)
    }

    func observeDailyReadingTime(in interval: DateInterval, calendar: Calendar, status: ReadingStatus? = nil)
        -> AsyncValueObservation<[Date: TimeInterval]> {
        ValueObservation.tracking { db in
            try Self.dailyReadingSeconds(db, in: interval, calendar: calendar, status: status)
                .mapValues { $0.values.reduce(0, +) }
        }
        .values(in: writer)
    }

    func observeReadingTimeOfDay(in period: DateInterval, calendar: Calendar, status: ReadingStatus? = nil)
        -> AsyncValueObservation<ReadingTimeOfDayStats> {
        ValueObservation.tracking { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT bookId, startedAt, endedAt, sessionId
                FROM readingInterval JOIN book ON book.id = readingInterval.bookId
                WHERE ? IS NULL OR book.readingStatus = ?
                ORDER BY bookId, endedAt
                """, arguments: [status, status])
            var stats = ReadingTimeOfDayStats()
            var bookID: String?
            var sessions: [String: ReadingTimeOfDayStats.Session] = [:]
            var legacySession: ReadingTimeOfDayStats.Session?
            var previousEnd: Date?

            // Follow the same contiguous-checkpoint rule as the per-book activity for legacy sessions.
            while let row = try rows.next() {
                let id: String = row["bookId"]
                let sessionID: String? = row["sessionId"]
                let startedAt = Date(timeIntervalSince1970: row["startedAt"])
                let endedAt = Date(timeIntervalSince1970: row["endedAt"])
                let seconds = endedAt.timeIntervalSince(startedAt)

                if bookID != id {
                    for session in sessions.values { stats.include(session, in: period, calendar: calendar) }
                    sessions.removeAll(keepingCapacity: true)
                }
                if let session = legacySession,
                   bookID != id || sessionID != nil || previousEnd.map({ startedAt > $0 }) == true {
                    stats.include(session, in: period, calendar: calendar)
                    legacySession = nil
                }

                if let sessionID {
                    var session = sessions[sessionID] ?? .init(start: startedAt, seconds: 0)
                    session.start = min(session.start, startedAt)
                    session.seconds += seconds
                    sessions[sessionID] = session
                } else if var session = legacySession {
                    session.start = min(session.start, startedAt)
                    session.seconds += seconds
                    legacySession = session
                } else {
                    legacySession = .init(start: startedAt, seconds: seconds)
                }
                bookID = id
                previousEnd = endedAt

                var start = max(startedAt, period.start)
                let end = min(endedAt, period.end)
                while start < end, let hour = calendar.dateInterval(of: .hour, for: start) {
                    let time = ReadingTimeOfDay(hour: calendar.component(.hour, from: start))
                    let segmentEnd = min(hour.end, end)
                    stats.readingSeconds[time, default: 0] += segmentEnd.timeIntervalSince(start)
                    start = segmentEnd
                }
            }

            if let legacySession { stats.include(legacySession, in: period, calendar: calendar) }
            for session in sessions.values { stats.include(session, in: period, calendar: calendar) }
            return stats
        }
        .values(in: writer)
    }

    private static func dailyReadingSeconds(_ db: Database, in interval: DateInterval, calendar: Calendar,
                                            status: ReadingStatus? = nil) throws
        -> [Date: [String: TimeInterval]] {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT bookId, startedAt, endedAt
            FROM readingInterval JOIN book ON book.id = readingInterval.bookId
            WHERE startedAt < ? AND endedAt > ? AND (? IS NULL OR book.readingStatus = ?)
            """, arguments: [interval.end.timeIntervalSince1970, interval.start.timeIntervalSince1970,
                              status, status])

        var dailySeconds: [Date: [String: TimeInterval]] = [:]
        while let row = try rows.next() {
            let bookID: String = row["bookId"]
            let startedAt = Date(timeIntervalSince1970: row["startedAt"])
            let endedAt = Date(timeIntervalSince1970: row["endedAt"])
            var start = max(startedAt, interval.start)
            let end = min(endedAt, interval.end)
            while start < end, let day = calendar.dateInterval(of: .day, for: start) {
                let segmentEnd = min(day.end, end)
                dailySeconds[day.start, default: [:]][bookID, default: 0] += segmentEnd.timeIntervalSince(start)
                start = segmentEnd
            }
        }
        return dailySeconds
    }

    func saveProgress(id: String, locator: String, progression: Double) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE book SET locator = ?, progression = ? WHERE id = ?",
                arguments: [locator, min(max(progression, 0), 1), id]
            )
        }
    }

    /// Returns the saved book when a single book changes to Finished.
    @discardableResult
    func setReadingStatus(_ status: ReadingStatus, for bookIDs: [String]) async throws -> Book? {
        try await writer.write { db in
            let date = Date()
            let startedAt = status == .reading ? date : nil
            let finishedAt = status == .finished ? date : nil
            let didNotFinishAt = status == .dnf ? date : nil
            for id in bookIDs {
                try db.execute(
                    sql: """
                        UPDATE book SET readingStatus = ?, startedReadingAt = COALESCE(startedReadingAt, ?),
                                        finishedReadingAt = ?, didNotFinishAt = ?
                        WHERE id = ? AND readingStatus <> ?
                        """,
                    arguments: [status, startedAt, finishedAt, didNotFinishAt, id, status]
                )
                if status == .finished, bookIDs.count == 1, db.changesCount > 0 {
                    return try Book.fetchOne(db, key: id)
                }
            }
            return nil
        }
    }

    func savePersonalReview(quarterStars: Int?, moods: Set<BookMood>, thoughts: String, for bookID: String,
                            ratingWasEdited: Bool = false) async throws {
        let savedThoughts = thoughts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : thoughts
        let orderedMoods = BookMood.allCases.filter { moods.contains($0) }
        let savedMoods = orderedMoods.isEmpty ? nil : String(decoding: try JSONEncoder().encode(orderedMoods), as: UTF8.self)
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE book SET personalRatingQuarterStars = ?, personalMoods = ?, personalThoughts = ?,
                        personalRatingUpdatedAt = CASE
                            WHEN ? IS NULL THEN NULL
                            WHEN personalRatingQuarterStars IS NOT ?
                                OR (? AND personalRatingUpdatedAt IS NULL) THEN ?
                            ELSE personalRatingUpdatedAt
                        END
                    WHERE id = ?
                    """,
                arguments: [quarterStars, savedMoods, savedThoughts, quarterStars, quarterStars,
                            ratingWasEdited, Date(), bookID]
            )
            guard db.changesCount > 0 else {
                throw RecordError.recordNotFound(databaseTableName: Book.databaseTableName, key: ["id": bookID.databaseValue])
            }
        }
    }

    func markReadingIfTBR(id: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE book SET readingStatus = ?, startedReadingAt = COALESCE(startedReadingAt, ?)
                    WHERE id = ? AND readingStatus = ?
                    """,
                arguments: [ReadingStatus.reading, Date(), id, ReadingStatus.tbr]
            )
        }
    }

    func setStartedReadingAt(_ date: Date?, for bookID: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE book SET startedReadingAt = ? WHERE id = ?",
                arguments: [date, bookID]
            )
        }
    }

    func setFinishedReadingAt(_ date: Date?, for bookID: String) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE book SET finishedReadingAt = ? WHERE id = ?",
                arguments: [date, bookID]
            )
        }
    }

    // MARK: Wishlist

    func isWishlisted(_ bookID: Int) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM wishlist WHERE id = ?)", arguments: [bookID]) ?? false
        }
    }

    func setWishlisted(_ book: DiscoveryBook, saved: Bool) async throws {
        try await writer.write { db in
            if saved {
                let data = try JSONEncoder().encode(book)
                try db.execute(
                    sql: "INSERT INTO wishlist (id, book, savedAt) VALUES (?, ?, ?) ON CONFLICT(id) DO NOTHING",
                    arguments: [book.id, data, Date()]
                )
            } else {
                try Self.removeWishlistBook(book.id, in: db)
            }
        }
    }

    func wishlistBooks() async throws -> [DiscoveryBook] {
        try await writer.read { try Self.wishlistBooks(in: $0) }
    }

    func observeWishlist() -> AsyncValueObservation<[DiscoveryBook]> {
        ValueObservation.tracking { db in
            try Self.wishlistBooks(in: db)
        }.values(in: writer)
    }

    func mergeWishlistBook(_ wishlistID: Int, into bookID: String, metadata: HardcoverMetadata?) async throws -> Bool {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: bookID),
                  book.hardcoverBookID == nil || book.hardcoverBookID == wishlistID else { return false }
            try Self.removeWishlistBook(wishlistID, in: db)
            guard db.changesCount > 0 else { return false }
            book.hardcoverBookID = wishlistID
            if let metadata, metadata.bookID == wishlistID { book = metadata.filling(book) }
            try book.update(db)
            return true
        }
    }

    private static func wishlistBooks(in db: Database) throws -> [DiscoveryBook] {
        let books = try Data.fetchAll(db, sql: "SELECT book FROM wishlist ORDER BY savedAt DESC, id DESC")
        let decoder = JSONDecoder()
        return try books.map { try decoder.decode(DiscoveryBook.self, from: $0) }
    }

    private static func removeWishlistBook(_ id: Int, in db: Database) throws {
        try db.execute(sql: "DELETE FROM wishlist WHERE id = ?", arguments: [id])
    }

    // MARK: Bookmarks

    func addBookmark(_ bookmark: Bookmark) async throws {
        try await writer.write { try bookmark.insert($0) }
    }

    func deleteBookmark(id: String) async throws {
        _ = try await writer.write { try Bookmark.deleteOne($0, key: id) }
    }

    /// A book's bookmarks in reading order, now and whenever they change.
    func observeBookmarks(bookId: String) -> AsyncValueObservation<[Bookmark]> {
        ValueObservation
            .tracking { db in
                try Bookmark
                    .filter(Column("bookId") == bookId)
                    .order(Column("progression"), Column("createdAt"))
                    .fetchAll(db)
            }
            .values(in: writer)
    }

    // MARK: Highlights

    func addHighlight(_ highlight: Highlight) async throws {
        try await writer.write { try highlight.insert($0) }
    }

    func updateHighlight(id: String, color: Highlight.Color? = nil, note: String? = nil) async throws {
        try await writer.write { db in
            guard var highlight = try Highlight.fetchOne(db, key: id) else { return }
            if let color { highlight.color = color }
            if let note { highlight.note = note }
            highlight.updatedAt = Date()
            try highlight.update(db)
        }
    }

    func deleteHighlight(id: String) async throws {
        _ = try await writer.write { try Highlight.deleteOne($0, key: id) }
    }

    /// A book's highlights in reading order, now and whenever they change.
    func observeHighlights(bookId: String) -> AsyncValueObservation<[Highlight]> {
        ValueObservation
            .tracking { db in
                try Highlight
                    .filter(Column("bookId") == bookId)
                    .order(Column("progression"), Column("createdAt"))
                    .fetchAll(db)
            }
            .values(in: writer)
    }

    // MARK: Shelves

    /// Creates or reuses a shelf by name and adds the supplied books in the same transaction.
    @discardableResult
    func createShelf(named name: String, adding bookIDs: [String] = []) async throws -> Shelf? {
        let clean = Shelf.cleanName(name)
        guard !clean.isEmpty else { return nil }
        return try await writer.write { db in
            let shelf: Shelf
            if let existing = try Shelf.fetchAll(db).first(where: { $0.name.caseInsensitiveCompare(clean) == .orderedSame }) {
                shelf = existing
            } else {
                shelf = Shelf(id: UUID().uuidString, name: clean, createdAt: Date())
                try shelf.insert(db)
            }
            for bookID in bookIDs {
                try BookShelf(bookId: bookID, shelfId: shelf.id).insert(db, onConflict: .ignore)
            }
            return shelf
        }
    }

    func renameShelf(id: String, to name: String) async throws {
        let clean = Shelf.cleanName(name)
        guard !clean.isEmpty else { return }
        try await writer.write { db in
            try db.execute(sql: "UPDATE shelf SET name = ? WHERE id = ?", arguments: [clean, id])
        }
    }

    /// Deletes a shelf. Its books stay in the library.
    func deleteShelf(id: String) async throws {
        _ = try await writer.write { try Shelf.deleteOne($0, key: id) }
    }

    func setBook(id bookId: String, onShelf shelfId: String, _ onShelf: Bool) async throws {
        try await setBooks(ids: [bookId], onShelf: shelfId, onShelf)
    }

    /// Adds books to a shelf or takes them off it, all or none.
    func setBooks(ids bookIds: [String], onShelf shelfId: String, _ onShelf: Bool) async throws {
        try await writer.write { db in
            for bookId in bookIds {
                let entry = BookShelf(bookId: bookId, shelfId: shelfId)
                if onShelf {
                    try entry.insert(db, onConflict: .ignore)
                } else {
                    try entry.delete(db)
                }
            }
        }
    }

    /// Every shelf and its books, now and whenever they change.
    func observeShelves() -> AsyncValueObservation<ShelfList> {
        ValueObservation
            .tracking { db in
                let shelves = try Shelf.fetchAll(db).sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                var shelfIdsByBook: [String: Set<String>] = [:]
                for entry in try BookShelf.fetchAll(db) {
                    shelfIdsByBook[entry.bookId, default: []].insert(entry.shelfId)
                }
                return ShelfList(shelves: shelves, shelfIdsByBook: shelfIdsByBook)
            }
            .values(in: writer)
    }

    /// Emits the full list of books now and whenever it changes.
    func observeBooks() -> AsyncValueObservation<[Book]> {
        ValueObservation
            .tracking { try Book.fetchAll($0) }
            .values(in: writer)
    }

    func enrichGoogleBooks(id: String, metadata: GoogleBooksMetadata, tags: [String]) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { return }
            let source = "https://books.google.com"
            if let desc = metadata.description,
               BookDetailsText.description(book.description) == nil,
               let longer = BookDetailsText.longerDescription(desc, than: book.description) {
                book.description = longer
                book.googleBooksFields["description"] = source
            }
            if book.format == .epub, let count = metadata.pageCount,
               book.pageCountSource == nil || book.pageCountSource == .estimated {
                book.pageCount = count
                book.pageCountSource = .googleBooks
                book.pageCountEditionKey = nil
                book.googleBooksFields["pages"] = source
            }
            if book.languages.isEmpty, let lang = metadata.language,
               BookDetailsText.languageCode(lang) != nil {
                book.languages = [lang]
                book.googleBooksFields["languages"] = source
            }
            if (book.publisher ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let publisher = metadata.publisher {
                book.publisher = publisher
                book.googleBooksFields["publisher"] = source
            }
            book.tags = tags
            if !tags.isEmpty { book.googleBooksFields["tags"] = source }
            if let rating = metadata.rating {
                book.googleBooksRating = rating.average
                book.googleBooksRatingsCount = rating.count
                book.googleBooksFields["rating"] = source
            }
            try book.update(db)
        }
    }

    func saveOpenLibraryRating(id: String, workKey: String, rating: CommunityRating?) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { return }
            if book.openLibraryWorkKey == nil { book.openLibraryWorkKey = workKey }
            if let rating {
                book.openLibraryRating = rating.average
                book.openLibraryRatingsCount = rating.count
                book.openLibraryFields["rating"] = workKey
            }
            try book.update(db)
        }
    }

    func saveGoogleBooksRating(id: String, rating: CommunityRating?) async throws {
        guard let rating else { return }
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { return }
            book.googleBooksRating = rating.average
            book.googleBooksRatingsCount = rating.count
            book.googleBooksFields["rating"] = "https://books.google.com"
            try book.update(db)
        }
    }

    /// Books whose Open Library / Google Books ratings were never checked or
    /// are over a month old, oldest first.
    func booksNeedingCommunityRatings(limit: Int) async throws -> [Book] {
        let staleBefore = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        return try await allBooks()
            .filter { ($0.communityRatingsUpdatedAt ?? .distantPast) < staleBefore }
            .sorted { ($0.communityRatingsUpdatedAt ?? .distantPast) < ($1.communityRatingsUpdatedAt ?? .distantPast) }
            .prefix(limit)
            .map { $0 }
    }

    func markCommunityRatingsChecked(id: String) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { return }
            book.communityRatingsUpdatedAt = Date()
            try book.update(db)
        }
    }

    func enrichISBNLabSubjects(id: String, subjects: [String]) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id), book.subjects.isEmpty else { return }
            book.subjects = subjects
            try book.update(db)
        }
    }

    func applyGoogleBooksManual(
        id: String,
        description: String?,
        pageCount: Int?,
        language: String?,
        publisher: String? = nil,
        tags: [String]?,
        genreDecision: GenreDecision?,
        rating: CommunityRating? = nil,
        sourceURL: String = "https://books.google.com"
    ) async throws -> Book {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { throw OpenLibraryError.missingBook }
            if let desc = description {
                book.description = desc
                book.googleBooksFields["description"] = sourceURL
            }
            if let count = pageCount, count > 0 {
                book.pageCount = count
                book.pageCountSource = .googleBooks
                book.pageCountEditionKey = nil
                book.googleBooksFields["pages"] = sourceURL
            }
            if let lang = language, BookDetailsText.languageCode(lang) != nil {
                book.languages = [lang]
                book.googleBooksFields["languages"] = sourceURL
            }
            if let publisher {
                book.publisher = publisher
                book.googleBooksFields["publisher"] = sourceURL
            }
            if let tags {
                book.tags = tags
                if !tags.isEmpty { book.googleBooksFields["tags"] = sourceURL }
            }
            if let decision = genreDecision, book.genreSource != "manual" {
                book.genres = decision.genres
                book.genreSource = decision.source
                if !decision.genres.isEmpty { book.googleBooksFields["genres"] = sourceURL }
            }
            if let rating {
                book.googleBooksRating = rating.average
                book.googleBooksRatingsCount = rating.count
                book.googleBooksFields["rating"] = sourceURL
            }
            try book.update(db)
            return book
        }
    }

    func saveTags(id: String, tags: [String]) async throws -> Book {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id) else { throw OpenLibraryError.missingBook }
            book.tags = tags
            try book.update(db)
            return book
        }
    }
}
