import Foundation
import GRDB

/// One reading session: intervals sharing a session ID collapsed into a
/// single entry (physical-book pauses, ebook checkpoints).
struct ReadingSession: Identifiable, Sendable {
    var sessionId: String?
    var startedAt: Date
    var endedAt: Date
    var seconds: Double
    var progressAdvanced: Double?
    /// `endedAt` of each underlying interval, to delete legacy sessions
    /// that have no session ID.
    var intervalEnds: [Double]

    var id: String {
        sessionId ?? "legacy-\(endedAt.timeIntervalSince1970)"
    }

    struct IntervalRow: Decodable, FetchableRecord {
        let startedAt: Double
        let endedAt: Double
        let sessionId: String?
        let progressAdvanced: Double?
    }
}

extension AppDatabase {
    /// All sessions for a book, newest first. Legacy intervals without a
    /// session ID group with an adjacent predecessor, matching
    /// `observeReadingActivity`.
    func observeReadingSessions(id: String) -> AsyncValueObservation<[ReadingSession]> {
        ValueObservation.tracking { db in
            let rows = try ReadingSession.IntervalRow.fetchAll(db, sql: """
                SELECT startedAt, endedAt, sessionId, progressAdvanced
                FROM readingInterval WHERE bookId = ? ORDER BY endedAt
                """, arguments: [id])
            var sessions: [ReadingSession] = []
            for row in rows {
                if var last = sessions.last,
                   (row.sessionId != nil && row.sessionId == last.sessionId)
                    || (row.sessionId == nil && last.sessionId == nil
                        && row.startedAt <= last.endedAt.timeIntervalSince1970) {
                    last.endedAt = Date(timeIntervalSince1970: row.endedAt)
                    last.seconds += row.endedAt - row.startedAt
                    if let advanced = row.progressAdvanced {
                        last.progressAdvanced = (last.progressAdvanced ?? 0) + advanced
                    }
                    last.intervalEnds.append(row.endedAt)
                    sessions[sessions.count - 1] = last
                } else {
                    sessions.append(ReadingSession(
                        sessionId: row.sessionId,
                        startedAt: Date(timeIntervalSince1970: row.startedAt),
                        endedAt: Date(timeIntervalSince1970: row.endedAt),
                        seconds: row.endedAt - row.startedAt,
                        progressAdvanced: row.progressAdvanced,
                        intervalEnds: [row.endedAt]))
                }
            }
            return sessions.reversed()
        }
        .values(in: writer)
    }

    /// Deletes a session. Deleting the most recent one also rolls the book's
    /// progression back by what that session advanced (clearing the reader
    /// locator for ebooks, so reopening doesn't jump forward again), and
    /// un-finishes the book if that session is what finished it. Older
    /// sessions affect stats only. Returns the updated book.
    @discardableResult
    func deleteReadingSession(bookID: String, session: ReadingSession) async throws -> Book? {
        try await writer.write { db in
            guard let book = try Book.fetchOne(db, key: bookID) else { return nil }
            let isLatest = try Self.isLatestSession(session, bookID: bookID, db: db)
            try Self.deleteIntervals(of: session, bookID: bookID, db: db)
            if isLatest {
                try Self.applyProgressionDelta(-(session.progressAdvanced ?? 0),
                                              session: session, newEnd: nil, book: book, db: db)
            }
            return try Book.fetchOne(db, key: bookID)
        }
    }

    /// Rewrites a session as a single interval with corrected start, end, and
    /// progress. Editing the most recent session moves the book's progression
    /// by the change in progress (and syncs finished status); older sessions
    /// affect stats only. Returns the updated book.
    @discardableResult
    func updateReadingSession(bookID: String, session: ReadingSession,
                              startedAt: Date, endedAt: Date,
                              progressAdvanced: Double?) async throws -> Book? {
        guard endedAt > startedAt else { return nil }
        return try await writer.write { db in
            guard let book = try Book.fetchOne(db, key: bookID) else { return nil }
            let isLatest = try Self.isLatestSession(session, bookID: bookID, db: db)
            try Self.deleteIntervals(of: session, bookID: bookID, db: db)
            try db.execute(sql: """
                INSERT OR REPLACE INTO readingInterval
                    (bookId, startedAt, endedAt, sessionId, progressAdvanced)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [bookID, startedAt.timeIntervalSince1970,
                                  endedAt.timeIntervalSince1970,
                                  session.sessionId ?? UUID().uuidString, progressAdvanced])
            if isLatest {
                let delta = (progressAdvanced ?? 0) - (session.progressAdvanced ?? 0)
                try Self.applyProgressionDelta(delta, session: session, newEnd: endedAt,
                                              book: book, db: db)
            }
            return try Book.fetchOne(db, key: bookID)
        }
    }

    private static func isLatestSession(_ session: ReadingSession, bookID: String,
                                        db: Database) throws -> Bool {
        let maxEnd = try Double.fetchOne(db, sql: """
            SELECT MAX(endedAt) FROM readingInterval WHERE bookId = ?
            """, arguments: [bookID])
        guard let maxEnd else { return false }
        return abs(maxEnd - session.endedAt.timeIntervalSince1970) < 0.001
    }

    private static func deleteIntervals(of session: ReadingSession, bookID: String,
                                        db: Database) throws {
        if let sessionId = session.sessionId {
            try db.execute(sql: "DELETE FROM readingInterval WHERE bookId = ? AND sessionId = ?",
                           arguments: [bookID, sessionId])
        } else {
            for end in session.intervalEnds {
                try db.execute(sql: """
                    DELETE FROM readingInterval
                    WHERE bookId = ? AND endedAt = ? AND sessionId IS NULL
                    """, arguments: [bookID, end])
            }
        }
    }

    /// Moves progression by `delta` after the latest session was edited
    /// (`newEnd` set) or deleted (`newEnd` nil), keeping finished status in
    /// sync when that session is what finished the book.
    private static func applyProgressionDelta(_ delta: Double, session: ReadingSession,
                                              newEnd: Date?, book: Book, db: Database) throws {
        let progression = min(max(book.progression + delta, 0), 1)
        let finishedBySession = book.readingStatus == .finished
            && book.finishedReadingAt.map { abs($0.timeIntervalSince(session.endedAt)) < 2 } == true
        var status = book.readingStatus
        var finishedAt = book.finishedReadingAt
        if progression >= 1, let newEnd, status == .reading || finishedBySession {
            status = .finished
            finishedAt = newEnd
        } else if progression < 1, finishedBySession {
            status = .reading
            finishedAt = nil
        }
        try db.execute(sql: """
            UPDATE book SET progression = ?, readingStatus = ?, finishedReadingAt = ?,
                locator = CASE WHEN ? THEN NULL ELSE locator END
            WHERE id = ?
            """, arguments: [progression, status, finishedAt,
                              delta != 0 && book.format != .physical, book.id])
    }
}
