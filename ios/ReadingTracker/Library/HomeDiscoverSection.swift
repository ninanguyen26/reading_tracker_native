import SwiftUI

struct HomeDiscoverSection: View {
    let library: [Book]
    let seeMore: () -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @AppStorage("home-discover-feedback") private var storedFeedback = Data()
    @AppStorage("home-discover-feedback-books") private var storedFeedbackBooks = Data()
    @State private var wishlist: [DiscoveryBook]?
    @State private var wishlistUnavailable = false
    @State private var wishlistRetry = 0
    @State private var selection: HomeRecommendation?
    @State private var visibleIDs: [Int] = []
    @State private var undo: Dismissal?
    @State private var candidates: [RecommendationCandidate] = []
    @State private var seen: [Int: DiscoveryBook] = [:]
    @State private var shownOnPage: [Int: DiscoveryBook] = [:]
    @State private var nextOffset: Int? = 0
    @State private var loading = false
    @State private var loadFailed = false
    @State private var loadAttempt = 0
    @State private var loadedAttempt: Int?
    @State private var catalogTaste: CatalogTaste?

    private struct CatalogTaste {
        let moods: [BookMood]
        let genres: [String]
    }

    private struct Dismissal: Identifiable {
        let id: Int
        let action: RecommendationFeedback
        let previousFeedback: RecommendationFeedback?
        let previousRow: [Int]
    }

    private var feedback: [Int: RecommendationFeedback] {
        (try? JSONDecoder().decode([Int: RecommendationFeedback].self, from: storedFeedback)) ?? [:]
    }

    private var feedbackBooks: [Int: RecommendationCandidate] {
        (try? JSONDecoder().decode([Int: RecommendationCandidate].self, from: storedFeedbackBooks)) ?? [:]
    }

    var body: some View {
        let ranked = wishlist.map {
            rank(candidates, wishlist: $0)
        } ?? []
        let picks = visiblePicks(in: ranked)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Discover")
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if nextOffset != nil && !loadFailed && !picks.isEmpty {
                    Button("See more", action: seeMore)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppPalette.accent)
                        .frame(minHeight: 44)
                }
            }
            if let undo {
                HStack {
                    Text(undo.action == .alreadyRead ? "Marked as already read" : "Book hidden")
                        .foregroundStyle(AppPalette.secondaryText)
                    Spacer()
                    Button("Undo") { undoDismissal(undo) }
                        .foregroundStyle(AppPalette.accent)
                        .frame(minHeight: 44)
                }
                .font(.subheadline)
                .task(id: undo.id) {
                    do {
                        try await Task.sleep(for: .seconds(8))
                        self.undo = nil
                    } catch {}
                }
            }
            if !picks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(picks) { pick in
                            Button { selection = pick } label: {
                                DiscoveryCover(book: pick.book)
                                    .frame(width: 96)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(pick.book.title)
                            .accessibilityIdentifier("discover-cover-\(pick.id)")
                        }
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("discover-covers")
            }
            if wishlistUnavailable {
                Button("Retry Discover") { wishlistRetry += 1 }
                    .foregroundStyle(AppPalette.accent)
            } else if loadFailed {
                Button("Retry picks") { loadAttempt += 1 }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppPalette.accent)
            } else if loading || wishlist == nil {
                ProgressView().accessibilityLabel("Loading Discover")
            } else if picks.isEmpty, nextOffset != nil {
                Button("See more", action: seeMore)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppPalette.accent)
            } else if picks.isEmpty {
                Text("No more picks right now.")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.secondaryText)
            }
        }
        .accessibilityIdentifier("home-discover")
        .onChange(of: picks.map(\.id)) { _ in
            for pick in picks { shownOnPage[pick.id] = pick.book }
        }
        .task(id: loadAttempt) {
            guard loadedAttempt != loadAttempt else { return }
            await loadPage(wishlist: wishlist ?? [], attempt: loadAttempt)
        }
        .task(id: wishlistRetry) {
            wishlistUnavailable = false
            do {
                for try await books in environment.database.observeWishlist() {
                    wishlist = books
                }
            } catch {
                if !Task.isCancelled { wishlistUnavailable = true }
            }
        }
        .sheet(item: $selection) { pick in
            DiscoveryBookPreview(
                book: pick.book,
                recommendationReason: pick.reason,
                likedRecommendation: feedback[pick.id] == .moreLikeThis
            ) { action in
                apply(action, to: pick, currentRow: picks.map(\.id))
            }
        }
    }

    private func visiblePicks(in ranked: [HomeRecommendation]) -> [HomeRecommendation] {
        let byID = Dictionary(ranked.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = visibleIDs.compactMap { byID[$0] }
        let replacements = ranked.filter { !visibleIDs.contains($0.id) }
        return Array((kept + replacements).prefix(HomeRecommendations.count))
    }

    private func rank(_ page: [RecommendationCandidate], wishlist: [DiscoveryBook],
                      excluding prior: [DiscoveryBook] = []) -> [HomeRecommendation] {
        HomeRecommendations.ranked(candidates: page, library: library, wishlist: wishlist + Array(seen.values) + prior,
                                   feedback: feedback, feedbackBooks: feedbackBooks, limit: HomeRecommendations.count * 2)
    }

    private func loadPage(wishlist initialWishlist: [DiscoveryBook], attempt: Int) async {
        guard nextOffset != nil else { return }
        loading = true
        loadFailed = false
        defer { if attempt == loadAttempt { loading = false } }
        let current = visiblePicks(in: rank(candidates, wishlist: initialWishlist))
        let prior = Array(shownOnPage.values) + current.map(\.book)
        let taste = catalogTaste ?? {
            let profile = HomeRecommendations.discoveryTaste(library: library, feedback: feedback, feedbackBooks: feedbackBooks)
            return CatalogTaste(moods: profile.moods, genres: profile.genres)
        }()
        catalogTaste = taste
        let seeds = HomeRecommendations.seeds(library: library, feedback: feedback, feedbackBooks: feedbackBooks)

        var fresh: [RecommendationCandidate] = []
        var offset = nextOffset
        do {
            for _ in 0..<3 {
                guard let pageOffset = offset else { break }
                let page = try await BookDiscoveryClient.discoverPicks(
                    moods: taste.moods, genres: taste.genres, offset: pageOffset, seeds: seeds
                )
                try Task.checkCancellation()
                var ids = Set(fresh.map(\.id))
                fresh += page.candidates.filter { ids.insert($0.id).inserted }
                offset = page.nextOffset
                if rank(fresh, wishlist: self.wishlist ?? initialWishlist, excluding: prior).count >= HomeRecommendations.count { break }
            }
            let replacements = rank(fresh, wishlist: self.wishlist ?? initialWishlist, excluding: prior)
            if !replacements.isEmpty || current.isEmpty {
                for book in prior { seen[book.id] = book }
                shownOnPage = [:]
                candidates = fresh
                visibleIDs = []
                undo = nil
            }
            nextOffset = offset
            loadedAttempt = attempt
        } catch {
            if !Task.isCancelled {
                loadFailed = true
                loadedAttempt = attempt
            }
        }
    }

    private func apply(_ action: RecommendationFeedback, to pick: HomeRecommendation, currentRow: [Int]) {
        let id = pick.id
        var updated = feedback
        var books = feedbackBooks
        books[id] = pick.candidate
        if action == .moreLikeThis {
            updated[id] = updated[id] == .moreLikeThis ? nil : action
            nextOffset = 0
            catalogTaste = nil
        } else {
            undo = Dismissal(id: id, action: action, previousFeedback: updated[id], previousRow: currentRow)
            updated[id] = action
            selection = nil
        }
        visibleIDs = currentRow
        storedFeedback = (try? JSONEncoder().encode(updated)) ?? Data()
        storedFeedbackBooks = (try? JSONEncoder().encode(books)) ?? Data()
    }

    private func undoDismissal(_ dismissal: Dismissal) {
        var updated = feedback
        updated[dismissal.id] = dismissal.previousFeedback
        visibleIDs = dismissal.previousRow
        storedFeedback = (try? JSONEncoder().encode(updated)) ?? Data()
        undo = nil
    }
}

struct DiscoverBooksScreen: View {
    let library: [Book]

    @EnvironmentObject private var environment: AppEnvironment
    @AppStorage("home-discover-feedback") private var storedFeedback = Data()
    @AppStorage("home-discover-feedback-books") private var storedFeedbackBooks = Data()
    @State private var wishlist: [DiscoveryBook]?
    @State private var wishlistFailed = false
    @State private var wishlistRetry = 0
    @State private var candidates: [RecommendationCandidate] = []
    @State private var nextOffset: Int? = 0
    @State private var request: Request? = Request(offset: 0)
    @State private var failedRequest: Request?
    @State private var preview: HomeRecommendation?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

    private struct Request: Equatable {
        let offset: Int
        var attempt = UUID()
    }

    private var feedback: [Int: RecommendationFeedback] {
        (try? JSONDecoder().decode([Int: RecommendationFeedback].self, from: storedFeedback)) ?? [:]
    }

    private var feedbackBooks: [Int: RecommendationCandidate] {
        (try? JSONDecoder().decode([Int: RecommendationCandidate].self, from: storedFeedbackBooks)) ?? [:]
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if wishlistFailed {
                    Button("Try again") { wishlistRetry += 1 }
                } else if let wishlist {
                    let picks = HomeRecommendations.ranked(
                        candidates: candidates, library: library, wishlist: wishlist,
                        feedback: feedback, feedbackBooks: feedbackBooks
                    )
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(picks) { pick in
                            Button { preview = pick } label: {
                                DiscoveryCover(book: pick.book)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(pick.book.title)
                            .accessibilityIdentifier("discover-all-cover-\(pick.id)")
                            .onAppear {
                                guard pick.id == picks.last?.id, request == nil, failedRequest == nil,
                                      let nextOffset else { return }
                                request = Request(offset: nextOffset)
                            }
                        }
                    }
                    if picks.isEmpty, request == nil, failedRequest == nil {
                        if let nextOffset {
                            ProgressView()
                                .accessibilityLabel("Finding more Discover picks")
                                .onAppear { request = Request(offset: nextOffset) }
                        } else {
                            Text("No more picks right now.")
                                .font(.subheadline)
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                    }
                }
                if request != nil || (wishlist == nil && !wishlistFailed && failedRequest == nil) {
                    ProgressView().accessibilityLabel("Loading more Discover picks")
                } else if let failure = failedRequest {
                    VStack(spacing: 8) {
                        Text("Couldn’t load Discover picks.").foregroundStyle(AppPalette.secondaryText)
                        Button("Try again") {
                            failedRequest = nil
                            request = Request(offset: failure.offset)
                        }
                    }
                    .font(.subheadline)
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("discover-all-scroll")
        .background(AppPalette.background)
        .navigationTitle("Discover")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .sheet(item: $preview) { pick in
            DiscoveryBookPreview(
                book: pick.book,
                recommendationReason: pick.reason,
                likedRecommendation: feedback[pick.id] == .moreLikeThis
            ) { action in
                apply(action, to: pick)
            }
        }
        .task(id: request) {
            guard let work = request else { return }
            await load(work)
        }
        .task(id: wishlistRetry) {
            wishlistFailed = false
            do {
                for try await books in environment.database.observeWishlist() {
                    wishlist = books
                }
            } catch {
                if !Task.isCancelled { wishlistFailed = true }
            }
        }
    }

    private func load(_ work: Request) async {
        do {
            let taste = HomeRecommendations.discoveryTaste(
                library: library, feedback: feedback, feedbackBooks: feedbackBooks
            )
            let seeds = HomeRecommendations.seeds(
                library: library, feedback: feedback, feedbackBooks: feedbackBooks
            )
            let page = try await BookDiscoveryClient.discoverPicks(
                moods: taste.moods, genres: taste.genres, offset: work.offset, seeds: seeds
            )
            guard !Task.isCancelled, request == work else { return }
            var seen = Set(candidates.map(\.id))
            candidates += page.candidates.filter { seen.insert($0.id).inserted }
            nextOffset = page.nextOffset
            request = nil
        } catch {
            guard !Task.isCancelled, request == work else { return }
            failedRequest = work
            request = nil
        }
    }

    private func apply(_ action: RecommendationFeedback, to pick: HomeRecommendation) {
        var updated = feedback
        var books = feedbackBooks
        books[pick.id] = pick.candidate
        if action == .moreLikeThis {
            updated[pick.id] = updated[pick.id] == .moreLikeThis ? nil : action
            candidates = []
            nextOffset = 0
            failedRequest = nil
            request = Request(offset: 0)
        } else {
            updated[pick.id] = action
            preview = nil
        }
        storedFeedback = (try? JSONEncoder().encode(updated)) ?? Data()
        storedFeedbackBooks = (try? JSONEncoder().encode(books)) ?? Data()
    }
}
