import AuthenticationServices
import Combine
import CryptoKit
import Foundation
import GRDB
import Security
import UIKit

protocol HardcoverEnriching: Sendable {
    func metadata(for book: Book) async throws -> HardcoverMetadata?
    func metadata(matchingISBN isbn: String) async throws -> HardcoverMetadata?
}

extension HardcoverEnriching {
    func metadata(matchingISBN isbn: String) async throws -> HardcoverMetadata? { nil }
}

struct HardcoverPublicationYears: Codable, Hashable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        var year: Int
        var sourceURL: String
    }

    var release: Entry? = nil
    var edition: Entry? = nil
}

struct HardcoverMetadata: Sendable {
    var bookID: Int
    var description: String?
    var series: [BookSeries]
    var genres: [String]
    var moods: [String]? = nil
    var contentWarnings: [String]? = nil
    var rating: Double? = nil
    var ratingsCount: Int? = nil
    /// Only populated by a unique, exact ISBN edition match. Never book-level pages.
    var pages: BookPageCount?
    /// Nil when the catalog server predates publication year support.
    var publicationYears: HardcoverPublicationYears? = nil
    /// Only populated by a unique, exact ISBN edition match, like pages.
    var publisher: String? = nil
    var sourceURL: String { "https://hardcover.app/books/\(bookID)" }

    func filling(_ original: Book) -> Book {
        var book = original
        book.hardcoverBookID = bookID
        applyDescription(to: &book)
        if book.series.isEmpty {
            book.series = series.filter { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !book.series.isEmpty { book.hardcoverFields["series"] = sourceURL }
        }
        applyGenreTags(to: &book)
        applyReadingMetadata(to: &book)
        if (book.publisher ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let publisher = BookDetailsText.nonempty([publisher ?? ""]).first {
            book.publisher = publisher
            book.hardcoverFields["publisher"] = sourceURL
        }
        if book.format == .epub || book.format.isFileless, let pages, pages.count > 0, pages.source == .hardcover,
           book.pageCountSource == nil || book.pageCountSource!.priority >= pages.source.priority {
            book.pageCount = pages.count
            book.pageCountSource = .hardcover
            book.pageCountEditionKey = pages.editionKey
        }
        return book
    }

    func applyDescription(to book: inout Book) {
        guard let text = BookDetailsText.longerDescription(description, than: book.description) else { return }
        book.description = text
        book.openLibraryFields.removeValue(forKey: "description")
        book.googleBooksFields.removeValue(forKey: "description")
        book.hardcoverFields["description"] = sourceURL
    }

    func applyGenreTags(to book: inout Book) {
        book.hardcoverGenres = BookDetailsText.nonempty(genres)
        if !book.hardcoverGenres.isEmpty { book.hardcoverFields["genres"] = sourceURL }
    }

    func applyReadingMetadata(to book: inout Book) {
        if let publicationYears { book.hardcoverPublicationYears = publicationYears }
        if book.hardcoverMoods == nil, let moods {
            let tags = BookDetailsText.hardcoverMoods(moods)
            book.hardcoverMoods = tags
            if !tags.isEmpty { book.hardcoverFields["moods"] = sourceURL }
        }
        if book.hardcoverContentWarnings == nil, let contentWarnings {
            let tags = BookDetailsText.nonempty(contentWarnings)
            book.hardcoverContentWarnings = tags
            if !tags.isEmpty { book.hardcoverFields["contentWarnings"] = sourceURL }
        }
        if book.hardcoverRatingsCount == nil, let ratingsCount, ratingsCount >= 0 {
            book.hardcoverRatingsCount = ratingsCount
            if ratingsCount > 0, let rating, rating.isFinite, (0...5).contains(rating) {
                book.hardcoverRating = rating
                book.hardcoverFields["rating"] = sourceURL
            }
        }
    }
}

extension AppDatabase {
    func enrichHardcover(id: String, metadata: HardcoverMetadata) async throws {
        try await writer.write { db in
            guard let latest = try Book.fetchOne(db, key: id),
                  latest.hardcoverBookID == nil || latest.hardcoverBookID == metadata.bookID else { return }
            try metadata.filling(latest).update(db)
        }
    }

    func booksMissingHardcoverReadingMetadata() async throws -> [Book] {
        try await writer.read { db in
            try Book.filter(sql: """
                hardcoverMoods IS NULL OR hardcoverContentWarnings IS NULL OR hardcoverRatingsCount IS NULL
                """).fetchAll(db)
        }
    }

    func saveHardcoverReadingMetadata(id: String, metadata: HardcoverMetadata?, recordNoMatch: Bool = false) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id), book.needsHardcoverReadingMetadata ||
                    (recordNoMatch && book.hardcoverPublicationYears == nil) else { return }
            if let metadata {
                // A fresh title/author/ISBN match replaces a stale ID.
                book.hardcoverBookID = metadata.bookID
                metadata.applyReadingMetadata(to: &book)
            } else {
                if book.hardcoverMoods == nil { book.hardcoverMoods = [] }
                if book.hardcoverContentWarnings == nil { book.hardcoverContentWarnings = [] }
                if book.hardcoverRatingsCount == nil { book.hardcoverRatingsCount = 0 }
                if recordNoMatch && book.hardcoverPublicationYears == nil {
                    book.hardcoverPublicationYears = HardcoverPublicationYears()
                }
            }
            try book.update(db)
        }
    }

    func saveHardcoverPublicationYears(id: String, isbn: String?, bookID: Int?, years: HardcoverPublicationYears) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id), book.isbn == isbn,
                  bookID == nil || book.hardcoverBookID == nil || book.hardcoverBookID == bookID,
                  book.hardcoverPublicationYears == nil else { return }
            book.hardcoverPublicationYears = years
            try book.update(db)
        }
    }

    func saveMissingHardcoverGenreTags(id: String, metadata: HardcoverMetadata) async throws {
        try await writer.write { db in
            guard var book = try Book.fetchOne(db, key: id), book.isAutomaticallyUnclassified,
                  book.hardcoverBookID == nil || book.hardcoverBookID == metadata.bookID,
                  book.hardcoverGenres.isEmpty else { return }
            metadata.applyGenreTags(to: &book)
            if !book.hardcoverGenres.isEmpty {
                book.hardcoverBookID = metadata.bookID
                try book.update(db)
            }
        }
    }
}

enum HardcoverError: LocalizedError {
    case request, rateLimited, unavailable, notConfigured, hardcoverAuth
    var errorDescription: String? {
        switch self {
        case .request: "Book metadata could not be loaded."
        case .rateLimited: "Book metadata lookup is busy. Try again later."
        case .unavailable: "Book metadata is temporarily unavailable."
        case .notConfigured: "The book metadata service has not been configured."
        case .hardcoverAuth: "Your Hardcover connection expired. Connect again in Settings."
        }
    }
}

/// The app talks to our catalog service for book data. When the user has
/// connected their Hardcover account in Settings, requests carry that
/// user's access token so the service uses their Hardcover quota for that
/// request only; otherwise the service uses its shared token.
actor HardcoverClient: HardcoverEnriching {
    static let shared = HardcoverClient()
    private let session: URLSession
    private let endpoint: URL?
    private var backoff = Date.distantPast

    init(session: URLSession = .shared, endpoint: URL? = HardcoverClient.configuredEndpoint) {
        self.session = session
        self.endpoint = endpoint
    }
    static var configuredEndpoint: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "MetadataServiceURL") as? String,
              let url = URL(string: value), url.scheme == "https", url.host != nil else { return nil }
        return url
    }
    func metadata(for book: Book) async throws -> HardcoverMetadata? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-hardcover-reading-tags-fixture") {
            guard book.title == "Field Notes" else { return nil }
            return HardcoverMetadata(bookID: 42, description: nil, series: [], genres: [],
                                     moods: ["Reflective", "Tense"], contentWarnings: ["Blood"],
                                     rating: 4.24, ratingsCount: 1283, pages: nil)
        }
        #endif
        let isbn = OpenLibraryISBN.normalize(book.isbn)
        guard isbn != nil || (!book.title.isEmpty && !book.author.isEmpty) else { return nil }
        return try await lookup(Lookup(isbn: isbn, title: String(book.title.prefix(500)), author: String(book.author.prefix(300))))
    }

    func metadata(matchingISBN isbn: String) async throws -> HardcoverMetadata? {
        guard let isbn = OpenLibraryISBN.normalize(isbn) else { return nil }
        return try await lookup(Lookup(isbn: isbn, title: "", author: ""))
    }

    private func lookup(_ input: Lookup) async throws -> HardcoverMetadata? {
        guard let endpoint else { throw HardcoverError.notConfigured }
        guard Date() >= backoff else { throw HardcoverError.rateLimited }
        let isbn = input.isbn
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 90 // Accommodate Render Free cold starts in a background task.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(input)
        request = try await HardcoverAccount.shared.authorize(request)
        let usedUserToken = request.value(forHTTPHeaderField: "Authorization") != nil
        for attempt in 0..<2 {
            try Task.checkCancellation()
            do {
                let (data, raw) = try await session.data(for: request)
                try Task.checkCancellation()
                guard let response = raw as? HTTPURLResponse else { throw HardcoverError.unavailable }
                if response.statusCode == 401, usedUserToken {
                    await HardcoverAccount.shared.handleUnauthorized()
                    throw HardcoverError.hardcoverAuth
                }
                if response.statusCode == 429 {
                    let delay = Double(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
                    // A connected user's own rate limit must not back off
                    // later disconnected (shared-token) lookups.
                    if !usedUserToken { backoff = Date().addingTimeInterval(max(60, delay)) }
                    throw HardcoverError.rateLimited
                }
                guard response.statusCode == 200 else { throw HardcoverError.unavailable }
                let result = try JSONDecoder().decode(Response.self, from: data)
                guard let record = result.metadata else { return nil }
                guard record.bookID > 0 else { throw HardcoverError.request }
                var pages: BookPageCount?
                if let edition = record.exactEdition, edition.id > 0, edition.pages > 0,
                   let isbn, OpenLibraryISBN.normalize(edition.isbn) == isbn {
                    pages = BookPageCount(count: edition.pages, source: .hardcover,
                        editionKey: "https://hardcover.app/books/\(record.bookID)/editions/\(edition.id)")
                }
                let bookURL = "https://hardcover.app/books/\(record.bookID)"
                let publicationYears = record.publicationYears.map { years in
                    var result = HardcoverPublicationYears()
                    if let year = years.releaseYear, (1...9999).contains(year) {
                        result.release = .init(year: year, sourceURL: bookURL)
                    }
                    if let edition = years.exactEdition, edition.id > 0, (1...9999).contains(edition.year),
                       let isbn, OpenLibraryISBN.normalize(edition.isbn) == isbn {
                        result.edition = .init(year: edition.year, sourceURL: "\(bookURL)/editions/\(edition.id)")
                    }
                    return result
                }
                return HardcoverMetadata(bookID: record.bookID, description: record.description,
                    series: record.series, genres: record.genres, moods: record.moods,
                    contentWarnings: record.contentWarnings, rating: record.rating,
                    ratingsCount: record.ratingsCount, pages: pages, publicationYears: publicationYears,
                    publisher: BookDetailsText.nonempty([record.publisher ?? ""]).first)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if case HardcoverError.rateLimited = error { throw error }
                if case HardcoverError.hardcoverAuth = error { throw error }
                if attempt == 1 { throw error }
                // A first request may wake Render without getting a usable response.
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        return nil
    }
    private struct Lookup: Encodable { var isbn: String?; var title: String; var author: String }
    private struct Response: Decodable { var metadata: Record? }
    private struct Record: Decodable {
        var bookID: Int
        var description: String?
        var series: [BookSeries]
        var genres: [String]
        var moods: [String]?
        var contentWarnings: [String]?
        var rating: Double?
        var ratingsCount: Int?
        var exactEdition: Edition?
        var publicationYears: PublicationYears?
        var publisher: String?
    }
    private struct Edition: Decodable { var id: Int; var isbn: String; var pages: Int }
    private struct PublicationYears: Decodable {
        struct Edition: Decodable { var id: Int; var isbn: String; var year: Int }
        var releaseYear: Int?
        var exactEdition: Edition?
    }
}

/// Optional Hardcover account connection (Settings → Hardcover).
/// OAuth authorization-code + PKCE with a public client (no secret);
/// tokens live only in this device's Keychain. When connected, catalog
/// requests carry the user's access token to our catalog service, which
/// uses it for that request only and never stores it. When disconnected,
/// catalog requests use the service's shared token exactly as before.
@MainActor
final class HardcoverAccount: ObservableObject {
    static let shared = HardcoverAccount()

    @Published private(set) var username: String?
    @Published private(set) var avatarURL: URL?
    @Published private(set) var isBusy = false
    @Published private(set) var errorMessage: String?

    var isConnected: Bool { record != nil }

    private struct Record: Codable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
        var username: String?
        var avatarURL: String?
    }

    private var record: Record? {
        didSet {
            username = record?.username
            avatarURL = record?.avatarURL.flatMap(URL.init(string:))
        }
    }
    private var didBackfillProfile = false
    private var refreshTask: Task<String?, Never>?
    private var authSession: ASWebAuthenticationSession?
    private let presenter = HardcoverAuthPresenter()
    private let session: URLSession

    // Public client ID for the native (PKCE, no secret) developer app.
    private static let clientID = "eea0e9de-847a-47df-b936-31083e0261d7"
    private static let redirectURI = "readingtracker://oauth/hardcover"
    private static let scopes = "read:catalog read:me:content"
    private static let userAgent = "ReadingTracker/1.0 (iOS)"

    init(session: URLSession = .shared) {
        self.session = session
        if let data = HardcoverKeychain.load() {
            record = try? JSONDecoder().decode(Record.self, from: data)
        }
        username = record?.username
        avatarURL = record?.avatarURL.flatMap(URL.init(string:))
    }

    // MARK: Catalog requests

    /// Attaches the connected user's access token, refreshing first if it
    /// is near expiry. Disconnected requests pass through unchanged. A
    /// connected user whose token cannot be refreshed fails this request
    /// instead of silently falling back to the shared token.
    func authorize(_ request: URLRequest) async throws -> URLRequest {
        guard record != nil else { return request }
        guard let token = await validAccessToken() else {
            throw record == nil ? HardcoverError.hardcoverAuth : HardcoverError.unavailable
        }
        var authorized = request
        authorized.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return authorized
    }

    /// The catalog service rejected the user's token (revoked or expired
    /// server-side): drop the connection so Settings shows reconnect.
    func handleUnauthorized() {
        guard record != nil else { return }
        clear(message: "Your Hardcover connection expired. Connect again in Settings.")
    }

    private func validAccessToken() async -> String? {
        guard let current = record else { return nil }
        if current.expiresAt > Date().addingTimeInterval(300) { return current.accessToken }
        // Single-flight: a refresh token rotates on every use and reuse
        // revokes the whole chain, so concurrent callers share one refresh.
        if let refreshTask { return await refreshTask.value }
        let task = Task { await self.performRefresh() }
        refreshTask = task
        let token = await task.value
        refreshTask = nil
        return token
    }

    private func performRefresh() async -> String? {
        guard let current = record else { return nil }
        do {
            let tokens = try await tokenRequest([
                "grant_type": "refresh_token",
                "refresh_token": current.refreshToken,
                "client_id": Self.clientID
            ])
            // A disconnect/reconnect during the refresh wins.
            guard record?.refreshToken == current.refreshToken else { return nil }
            let updated = Record(
                accessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken ?? current.refreshToken,
                expiresAt: Date().addingTimeInterval(tokens.expiresIn ?? 604_800),
                username: current.username,
                avatarURL: current.avatarURL)
            // Save the rotated pair before the new access token is used.
            save(updated)
            return updated.accessToken
        } catch HardcoverOAuthError.invalidGrant {
            clear(message: "Your Hardcover connection expired. Connect again in Settings.")
            return nil
        } catch {
            // Transient failure: stay connected, fail this request, and
            // never substitute the shared token while showing Connected.
            return nil
        }
    }

    // MARK: Connect / disconnect

    func connect() async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false; authSession = nil }
        let state = Self.randomBase64URL(byteCount: 16)
        let verifier = Self.randomBase64URL(byteCount: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
        var components = URLComponents(string: "https://hardcover.app/oauth2/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        guard let url = components.url else {
            errorMessage = "Could not connect to Hardcover. Try again."
            return
        }
        do {
            let callback = try await authenticate(url: url)
            let code = try Self.authorizationCode(from: callback, expectedState: state)
            let tokens = try await tokenRequest([
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": Self.redirectURI,
                "client_id": Self.clientID,
                "code_verifier": verifier
            ])
            guard let refreshToken = tokens.refreshToken else {
                throw HardcoverOAuthError.invalidResponse
            }
            let profile = (try? await fetchProfile(accessToken: tokens.accessToken)) ?? nil
            save(Record(
                accessToken: tokens.accessToken,
                refreshToken: refreshToken,
                expiresAt: Date().addingTimeInterval(tokens.expiresIn ?? 604_800),
                username: profile?.username,
                avatarURL: profile?.avatarURL))
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // The user closed the sign-in sheet; not an error.
        } catch {
            errorMessage = "Could not connect to Hardcover. Try again."
        }
    }

    func disconnect() async {
        guard !isBusy, let current = record else { return }
        isBusy = true
        defer { isBusy = false }
        // Best-effort revocation; the local connection is dropped either way.
        var request = URLRequest(url: URL(string: "https://api.hardcover.app/oauth2/revoke")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = Self.formEncode(["token": current.refreshToken, "client_id": Self.clientID])
        _ = try? await session.data(for: request)
        clear(message: nil)
    }

    private func authenticate(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: url, callbackURLScheme: "readingtracker"
            ) { callbackURL, error in
                if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else {
                    continuation.resume(throwing: error ?? HardcoverOAuthError.invalidResponse)
                }
            }
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            authSession = session
            if !session.start() {
                continuation.resume(throwing: HardcoverOAuthError.invalidResponse)
            }
        }
    }

    private static func authorizationCode(from callback: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == expectedState,
              let issuer = value("iss"),
              issuer == "https://api.hardcover.app" || issuer == "https://api.hardcover.app/",
              value("error") == nil,
              let code = value("code"), !code.isEmpty
        else { throw HardcoverOAuthError.invalidResponse }
        return code
    }

    // MARK: Hardcover endpoints

    private struct TokenResponse: Decodable {
        var accessToken: String
        var refreshToken: String?
        var expiresIn: TimeInterval?
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiresIn = "expires_in"
        }
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: "https://api.hardcover.app/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = Self.formEncode(fields)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HardcoverOAuthError.invalidResponse
        }
        guard http.statusCode == 200 else {
            struct ErrorBody: Decodable { var error: String? }
            let code = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
            if code == "invalid_grant" || http.statusCode == 401 {
                throw HardcoverOAuthError.invalidGrant
            }
            throw HardcoverOAuthError.invalidResponse
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private struct Profile {
        var username: String?
        var avatarURL: String?
    }

    private func fetchProfile(accessToken: String) async throws -> Profile? {
        var request = URLRequest(url: URL(string: "https://api.hardcover.app/v1/graphql")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["query": "{ me { id username name image { url } } }"])
        let (data, _) = try await session.data(for: request)
        struct ProfileResponse: Decodable {
            struct DataField: Decodable {
                struct Me: Decodable {
                    struct Image: Decodable { var url: String? }
                    var username: String?
                    var name: String?
                    var image: Image?
                }
                var me: [Me]?
            }
            var data: DataField?
        }
        let profile = try JSONDecoder().decode(ProfileResponse.self, from: data)
        guard let me = profile.data?.me?.first else { return nil }
        let avatar = me.image?.url.flatMap { value -> String? in
            guard let url = URL(string: value), url.scheme == "https" else { return nil }
            return url.absoluteString
        }
        return Profile(username: me.username, avatarURL: avatar)
    }

    /// Connections made before the avatar was stored have no avatar URL;
    /// fetch it once per launch when Settings appears.
    func refreshProfileIfNeeded() async {
        guard !didBackfillProfile, let current = record,
              current.username == nil || current.avatarURL == nil else { return }
        didBackfillProfile = true
        guard let token = await validAccessToken(),
              let profile = (try? await fetchProfile(accessToken: token)) ?? nil,
              var updated = record else { return }
        updated.username = profile.username ?? updated.username
        updated.avatarURL = profile.avatarURL ?? updated.avatarURL
        save(updated)
    }

    // MARK: Storage

    private func save(_ newRecord: Record) {
        if let data = try? JSONEncoder().encode(newRecord) {
            HardcoverKeychain.save(data)
        }
        record = newRecord
    }

    private func clear(message: String?) {
        HardcoverKeychain.delete()
        record = nil
        errorMessage = message
    }

    private static func formEncode(_ fields: [String: String]) -> Data {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let body = fields.sorted { $0.key < $1.key }
            .map { "\($0.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
        return Data(body.utf8)
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64URLEncodedString()
    }
}

private enum HardcoverOAuthError: Error {
    case invalidGrant
    case invalidResponse
}

private final class HardcoverAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? UIWindow()
    }
}

/// Tokens only, in this device's Keychain; never synced or backed up.
private enum HardcoverKeychain {
    private static let service = "com.apphibian-llc.readingtracker.hardcover"
    private static let account = "oauth"

    private static var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func save(_ data: Data) {
        delete()
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

#if DEBUG
/// Explicit diagnostic using a public catalog ISBN; does not touch the user's library.
enum HardcoverSmokeTest {
    static func run() async {
        var book = Book(id: "catalog-smoke", title: "Fantastic Mr. Fox", author: "Roald Dahl", format: .epub,
                        fileName: "", size: 0, addedAt: Date(), progression: 0)
        book.isbn = "9780140328721"
        do {
            let result = try await HardcoverClient.shared.metadata(for: book)
            NSLog("HARDCOVER_SMOKE matched=%@ description=%@ series=%@ genres=%@ exactPages=%@", String(result != nil),
                  String(BookDetailsText.description(result?.description) != nil), String(!(result?.series.isEmpty ?? true)),
                  String(!(result?.genres.isEmpty ?? true)), String(result?.pages?.source == .hardcover))
        } catch { NSLog("HARDCOVER_SMOKE failed=%@", error.localizedDescription) }
    }
}
#endif
