import CryptoKit
import Foundation
import GRDB
import NaturalLanguage

/// Semantic ("Mood & Themes") search over book metadata: each book's
/// description + genres + Hardcover moods + content warnings embedded once
/// with Apple's on-device `NLEmbedding`, ranked by cosine similarity.
/// Title/author are deliberately excluded — keyword search owns those.
enum BookEmbedding {
    /// Bump when the model or embedded-text recipe changes; stale rows
    /// re-embed on next launch.
    static let modelVersion = 4
    /// Cosine floor for a book's BEST segment match, calibrated
    /// 2026-12-15 from score-debug eval: negatives topped at 0.507
    /// (underwater basket weaving), 0.502 (gibberish), 0.472 (quantum
    /// tax accounting); grief real matches ran 0.568-0.521.
    static let similarityFloor: Float = 0.52
    /// Drop semantic hits below this fraction of the top semantic score.
    /// Absent-topic queries show one outlier segment then a cliff
    /// (0.507 -> 0.408); real queries decay gradually.
    static let relativeCutoff: Float = 0.85
    static let maxResults = 20
    /// Semantic search needs a few characters; shorter queries are
    /// title/author territory.
    static let minimumQueryLength = 3

    /// Per-segment texts embedded separately; a book's score is its best
    /// segment match. Averaging everything into one vector diluted the
    /// premise signal amid marketing copy ("time travel" missed a book
    /// literally tagged Time Travel). Description is chunked into
    /// overlapping two-sentence windows.
    static func segments(for book: Book) -> [(key: String, text: String)] {
        var segments: [(String, String)] = []
        if let description = book.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            let sentences = splitSentences(description)
            if sentences.count <= 2 {
                segments.append(("description", description))
            } else {
                for i in 0..<(sentences.count - 1) {
                    segments.append(("description\(i)",
                                     sentences[i] + " " + sentences[i + 1]))
                }
            }
        }
        if !book.genres.isEmpty {
            segments.append(("genres",
                             "Genres: " + book.genres.map(\.displayName).joined(separator: ", ")))
        }
        if let moods = book.hardcoverMoods, !moods.isEmpty {
            segments.append(("moods", "Moods: " + moods.joined(separator: ", ")))
        }
        if !book.tags.isEmpty {
            segments.append(("tags", "Tags: " + book.tags.joined(separator: ", ")))
        }
        if let warnings = book.hardcoverContentWarnings, !warnings.isEmpty {
            segments.append(("warnings",
                             "Content warnings: " + warnings.joined(separator: ", ")))
        }
        if let personal = book.personalMoods, !personal.isEmpty {
            segments.append(("personalMoods",
                             "Moods: " + personal.map(\.rawValue).joined(separator: ", ")))
        }
        return segments
    }

    static func splitSentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var sentences: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { sentences.append(sentence) }
            return true
        }
        return sentences.isEmpty ? [text] : sentences
    }

    /// Books whose structured tags exactly match the whole query
    /// (single mood words and multi-word tags like "Time Travel" alike)
    /// (Hardcover moods, genres, user tags, content warnings, personal
    /// moods). Single mood words are where embeddings are weakest and
    /// structured data strongest, so these rank ahead of semantic hits.
    /// Description text is deliberately not exact-matched.
    static func exactTagMatches(query: String, in books: [Book]) -> [Book] {
        let word = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !word.isEmpty else { return [] }
        return books.filter { book in
            let tags = (book.hardcoverMoods ?? [])
                + book.genres.flatMap { [$0.displayName, $0.rawValue] }
                + book.tags
                + (book.hardcoverContentWarnings ?? [])
                + (book.personalMoods ?? []).map(\.rawValue)
            return tags.contains { $0.lowercased() == word }
        }
    }

    static func sourceHash(of text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func encode(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func decode(_ data: Data) -> [Float] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// Cosine similarity; vectors are stored normalized, so this is a dot
    /// product when both sides came from `SemanticEmbedder`.
    static func similarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, normA: Float = 0, normB: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        guard normA > 0, normB > 0 else { return 0 }
        return dot / (normA.squareRoot() * normB.squareRoot())
    }

    struct SegmentVector: Sendable {
        let segment: String
        let vector: [Float]
    }

    /// Every candidate scored by its best segment, best first, with the
    /// winning segment named (score-debug calibration).
    static func scored(queryVector: [Float],
                       candidates: [(book: Book, vectors: [SegmentVector])],
                       excluding: Set<String> = [])
        -> [(book: Book, score: Float, segment: String)] {
        candidates
            .filter { !excluding.contains($0.book.id) }
            .map { candidate in
                let best = candidate.vectors
                    .map { (segment: $0.segment,
                            score: similarity(queryVector, $0.vector)) }
                    .max { $0.score < $1.score }
                return (book: candidate.book,
                        score: best?.score ?? 0,
                        segment: best?.segment ?? "-")
            }
            .sorted { $0.score > $1.score }
    }

    /// Books ranked by their best segment similarity to the query,
    /// floor and cap applied, `excluding` ids removed.
    static func rank(queryVector: [Float],
                     candidates: [(book: Book, vectors: [SegmentVector])],
                     excluding: Set<String> = [],
                     floor: Float = similarityFloor,
                     limit: Int = maxResults) -> [Book] {
        let all = scored(queryVector: queryVector, candidates: candidates,
                         excluding: excluding)
        let threshold = max(floor, (all.first?.score ?? 0) * relativeCutoff)
        return all
            .filter { $0.score >= threshold }
            .prefix(limit)
            .map(\.book)
    }
}

/// Wraps `NLEmbedding` sentence embeddings. An actor because embedding
/// instances are not thread-safe; models are cached per language.
actor SemanticEmbedder {
    static let shared = SemanticEmbedder()

    private var models: [NLLanguage: NLEmbedding] = [:]

    /// Normalized embedding of arbitrary text: sentence-split, embed each
    /// sentence, average. Nil when no model covers the language or no
    /// sentence embeds.
    func vector(for text: String, language: NLLanguage = .english) -> [Float]? {
        guard let model = model(for: language) ?? model(for: .english) else { return nil }
        var sum: [Double] = []
        var count = 0
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty, let vector = model.vector(for: sentence) {
                if sum.isEmpty { sum = [Double](repeating: 0, count: vector.count) }
                if vector.count == sum.count {
                    for i in sum.indices { sum[i] += vector[i] }
                    count += 1
                }
            }
            return true
        }
        guard count > 0 else { return nil }
        let averaged = sum.map { $0 / Double(count) }
        let norm = averaged.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard norm > 0 else { return nil }
        return averaged.map { Float($0 / norm) }
    }

    private func model(for language: NLLanguage) -> NLEmbedding? {
        if let cached = models[language] { return cached }
        guard let model = NLEmbedding.sentenceEmbedding(for: language) else { return nil }
        models[language] = model
        return model
    }
}

extension Book {
    /// Language to embed this book in: its first declared language when
    /// NLEmbedding supports it, else English.
    var embeddingLanguage: NLLanguage {
        for tag in languages {
            let language = NLLanguage(rawValue: String(tag.prefix(2)).lowercased())
            if NLEmbedding.sentenceEmbedding(for: language) != nil {
                return language
            }
        }
        return .english
    }
}

extension AppDatabase {
    struct BookEmbeddingRow: Decodable, FetchableRecord, Sendable {
        let bookId: String
        let segment: String
        let vector: Data
        let sourceHash: String
        let modelVersion: Int
    }

    /// All stored segment embeddings by book id, live-updating as
    /// backfill writes.
    func observeBookEmbeddings() -> AsyncValueObservation<[String: [BookEmbedding.SegmentVector]]> {
        ValueObservation.tracking { db in
            let rows = try BookEmbeddingRow.fetchAll(db, sql: """
                SELECT bookId, segment, vector, sourceHash, modelVersion
                FROM bookEmbedding WHERE modelVersion = ?
                """, arguments: [BookEmbedding.modelVersion])
            var byBook: [String: [BookEmbedding.SegmentVector]] = [:]
            for row in rows {
                byBook[row.bookId, default: []].append(
                    BookEmbedding.SegmentVector(
                        segment: row.segment,
                        vector: BookEmbedding.decode(row.vector)))
            }
            return byBook
        }
        .values(in: writer)
    }

    /// Embeds every segment whose text changed (or was never embedded),
    /// in background batches; deletes rows for segments/books that no
    /// longer have source text. Hash comparison makes later enrichment
    /// re-embed automatically.
    func backfillBookEmbeddings() async {
        do {
            let (books, existing) = try await writer.read { db -> ([Book], [String: BookEmbeddingRow]) in
                let books = try Book.fetchAll(db)
                let rows = try BookEmbeddingRow.fetchAll(db, sql: """
                    SELECT bookId, segment, vector, sourceHash, modelVersion
                    FROM bookEmbedding
                    """)
                return (books, Dictionary(uniqueKeysWithValues: rows.map {
                    ("\($0.bookId)|\($0.segment)", $0)
                }))
            }
            var pending: [(book: Book, key: String, text: String, hash: String)] = []
            var wanted: Set<String> = []
            for book in books {
                for segment in BookEmbedding.segments(for: book) {
                    let id = "\(book.id)|\(segment.key)"
                    wanted.insert(id)
                    let hash = BookEmbedding.sourceHash(of: segment.text)
                    if let row = existing[id],
                       row.sourceHash == hash,
                       row.modelVersion == BookEmbedding.modelVersion {
                        continue
                    }
                    pending.append((book, segment.key, segment.text, hash))
                }
            }
            let stale = existing.values.filter {
                !wanted.contains("\($0.bookId)|\($0.segment)")
            }
            if !stale.isEmpty {
                try await writer.write { db in
                    for row in stale {
                        try db.execute(sql: """
                            DELETE FROM bookEmbedding WHERE bookId = ? AND segment = ?
                            """, arguments: [row.bookId, row.segment])
                    }
                }
            }
            for batchStart in stride(from: 0, to: pending.count, by: 50) {
                let batch = pending[batchStart..<min(batchStart + 50, pending.count)]
                var embedded: [(id: String, segment: String, vector: Data, hash: String)] = []
                for item in batch {
                    if let vector = await SemanticEmbedder.shared.vector(
                        for: item.text, language: item.book.embeddingLanguage) {
                        embedded.append((item.book.id, item.key,
                                         BookEmbedding.encode(vector), item.hash))
                    }
                }
                if !embedded.isEmpty {
                    try await writer.write { db in
                        for row in embedded {
                            try db.execute(sql: """
                                INSERT OR REPLACE INTO bookEmbedding
                                    (bookId, segment, vector, sourceHash, modelVersion)
                                VALUES (?, ?, ?, ?, ?)
                                """, arguments: [row.id, row.segment, row.vector,
                                                  row.hash, BookEmbedding.modelVersion])
                        }
                    }
                }
                await Task.yield()
            }
        } catch {
            // Search degrades to title/author only; next launch retries.
        }
    }
}
