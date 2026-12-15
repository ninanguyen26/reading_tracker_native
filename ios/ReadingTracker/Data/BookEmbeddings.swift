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
    static let modelVersion = 3
    /// Cosine floor below which a book is not a mood/theme match. Tunable
    /// knob: calibrate from real query score distributions. 0.35 cut real
    /// matches for single mood words ("tense" surfaced 2 books in a
    /// thriller-heavy library); 0.30 with segment weighting is the retry.
    static let similarityFloor: Float = 0.30
    /// Genres/moods count this many times in the sentence average.
    /// Weighting them 3x (modelVersion 2) hurt: label phrasing swamped
    /// description prose and cozy/romance topped "tense". Back to 1x;
    /// the knobs stay for future experiments.
    static let tagWeight = 1
    static let warningWeight = 1
    static let maxResults = 20
    /// Semantic search needs a few characters; shorter queries are
    /// title/author territory.
    static let minimumQueryLength = 3

    /// The text embedded for a book, or nil when it has no description,
    /// genres, moods, or content warnings to embed.
    static func sourceText(for book: Book) -> String? {
        var segments: [String] = []
        if let description = book.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            segments.append(description)
        }
        if !book.genres.isEmpty {
            segments.append("Genres: " + book.genres.map(\.displayName).joined(separator: ", "))
        }
        if let moods = book.hardcoverMoods, !moods.isEmpty {
            segments.append("Moods: " + moods.joined(separator: ", "))
        }
        if let warnings = book.hardcoverContentWarnings, !warnings.isEmpty {
            segments.append("Content warnings: " + warnings.joined(separator: ", "))
        }
        return segments.isEmpty ? nil : segments.joined(separator: "\n")
    }

    /// Source segments with embedding weights: description sentences count
    /// once each; genre/mood lines count `tagWeight` times, warnings
    /// `warningWeight` times.
    static func weightedSegments(for book: Book) -> [(text: String, weight: Int)] {
        var segments: [(String, Int)] = []
        if let description = book.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            segments.append((description, 1))
        }
        if !book.genres.isEmpty {
            segments.append(("Genres: " + book.genres.map(\.displayName).joined(separator: ", "), tagWeight))
        }
        if let moods = book.hardcoverMoods, !moods.isEmpty {
            segments.append(("Moods: " + moods.joined(separator: ", "), tagWeight))
        }
        if let warnings = book.hardcoverContentWarnings, !warnings.isEmpty {
            segments.append(("Content warnings: " + warnings.joined(separator: ", "), warningWeight))
        }
        return segments
    }

    /// Books whose structured tags exactly match a single-word query
    /// (Hardcover moods, genres, user tags, content warnings, personal
    /// moods). Single mood words are where embeddings are weakest and
    /// structured data strongest, so these rank ahead of semantic hits.
    /// Description text is deliberately not exact-matched.
    static func exactTagMatches(query: String, in books: [Book]) -> [Book] {
        let word = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !word.isEmpty, !word.contains(" ") else { return [] }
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

    /// Books ranked by similarity to the query vector, floor and cap
    /// applied, `excluding` ids (already shown under Title & Author) removed.
    static func rank(queryVector: [Float],
                     candidates: [(book: Book, vector: [Float])],
                     excluding: Set<String> = [],
                     floor: Float = similarityFloor,
                     limit: Int = maxResults) -> [Book] {
        candidates
            .filter { !excluding.contains($0.book.id) }
            .map { (book: $0.book, score: similarity(queryVector, $0.vector)) }
            .filter { $0.score >= floor }
            .sorted { $0.score > $1.score }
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
        vector(for: [(text, 1)], language: language)
    }

    /// Weighted variant: each segment's sentences count `weight` times in
    /// the average.
    func vector(for segments: [(text: String, weight: Int)],
                language: NLLanguage = .english) -> [Float]? {
        guard let model = model(for: language) ?? model(for: .english) else { return nil }
        var sum: [Double] = []
        var count = 0
        for segment in segments {
            let text = segment.text
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                let sentence = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sentence.isEmpty, let vector = model.vector(for: sentence) {
                    if sum.isEmpty { sum = [Double](repeating: 0, count: vector.count) }
                    if vector.count == sum.count {
                        for i in sum.indices { sum[i] += vector[i] * Double(segment.weight) }
                        count += segment.weight
                    }
                }
                return true
            }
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
        let vector: Data
        let sourceHash: String
        let modelVersion: Int
    }

    /// All stored embeddings by book id, live-updating as backfill writes.
    func observeBookEmbeddings() -> AsyncValueObservation<[String: [Float]]> {
        ValueObservation.tracking { db in
            let rows = try BookEmbeddingRow.fetchAll(db, sql: """
                SELECT bookId, vector, sourceHash, modelVersion FROM bookEmbedding
                WHERE modelVersion = ?
                """, arguments: [BookEmbedding.modelVersion])
            return Dictionary(uniqueKeysWithValues: rows.map {
                ($0.bookId, BookEmbedding.decode($0.vector))
            })
        }
        .values(in: writer)
    }

    /// Embeds every book whose source text changed (or was never embedded),
    /// in background batches. Hash comparison makes later enrichment —
    /// a description or moods arriving after import — re-embed
    /// automatically, with no hooks in the metadata pipeline.
    func backfillBookEmbeddings() async {
        do {
            let (books, existing) = try await writer.read { db -> ([Book], [String: BookEmbeddingRow]) in
                let books = try Book.fetchAll(db)
                let rows = try BookEmbeddingRow.fetchAll(db, sql: """
                    SELECT bookId, vector, sourceHash, modelVersion FROM bookEmbedding
                    """)
                return (books, Dictionary(uniqueKeysWithValues: rows.map { ($0.bookId, $0) }))
            }
            var pending: [(book: Book, text: String, hash: String)] = []
            var staleIds: [String] = []
            for book in books {
                guard let text = BookEmbedding.sourceText(for: book) else {
                    if existing[book.id] != nil { staleIds.append(book.id) }
                    continue
                }
                let hash = BookEmbedding.sourceHash(of: text)
                if let row = existing[book.id],
                   row.sourceHash == hash,
                   row.modelVersion == BookEmbedding.modelVersion {
                    continue
                }
                pending.append((book, text, hash))
            }
            if !staleIds.isEmpty {
                try await writer.write { db in
                    for id in staleIds {
                        try db.execute(sql: "DELETE FROM bookEmbedding WHERE bookId = ?",
                                       arguments: [id])
                    }
                }
            }
            for batchStart in stride(from: 0, to: pending.count, by: 50) {
                let batch = pending[batchStart..<min(batchStart + 50, pending.count)]
                var embedded: [(id: String, vector: Data, hash: String)] = []
                for item in batch {
                    if let vector = await SemanticEmbedder.shared.vector(
                        for: BookEmbedding.weightedSegments(for: item.book),
                        language: item.book.embeddingLanguage) {
                        embedded.append((item.book.id, BookEmbedding.encode(vector), item.hash))
                    }
                }
                if !embedded.isEmpty {
                    try await writer.write { db in
                        for row in embedded {
                            try db.execute(sql: """
                                INSERT OR REPLACE INTO bookEmbedding
                                    (bookId, vector, sourceHash, modelVersion)
                                VALUES (?, ?, ?, ?)
                                """, arguments: [row.id, row.vector, row.hash,
                                                  BookEmbedding.modelVersion])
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
