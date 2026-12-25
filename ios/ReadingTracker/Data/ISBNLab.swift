import Foundation

struct ISBNLabMetadata: Sendable {
    var subjects: [String]
    var genres: [String]
}

protocol ISBNLabEnriching: Sendable {
    func metadata(isbn: String) async throws -> ISBNLabMetadata?
}

actor ISBNLabClient: ISBNLabEnriching {
    static let shared = ISBNLabClient()
    private let session: URLSession
    private var lastRequestTime: Date = .distantPast

    init(session: URLSession = .shared) { self.session = session }

    private func throttle() async throws {
        let wait = 1.0 - Date().timeIntervalSince(lastRequestTime)
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        lastRequestTime = Date()
    }

    func metadata(isbn: String) async throws -> ISBNLabMetadata? {
        // ISBNLab goes through the metadata backend, which holds the API
        // key in its environment. No key ships in the app.
        guard let base = HardcoverClient.configuredEndpoint?.deletingLastPathComponent() else { return nil }
        try Task.checkCancellation()
        try await throttle()
        struct Body: Encodable { let isbn: String }
        var request = URLRequest(url: base.appendingPathComponent("isbnlab"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("ReadingTracker/0.1 (contact via GitHub)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(Body(isbn: isbn))
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let subjects = (json["subjects"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let genres = (json["genres"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        guard !subjects.isEmpty || !genres.isEmpty else { return nil }
        return ISBNLabMetadata(subjects: subjects, genres: genres)
    }
}
