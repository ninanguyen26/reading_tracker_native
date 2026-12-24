import class PDFKit.PDFDocument
import struct ReadiumShared.Locator
import SwiftUI
import UniformTypeIdentifiers

private enum LibraryLayout: String, CaseIterable {
    case grid = "Grid"
    case card = "Card"
}

struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject private var voice = VoiceReadController.shared
    @AppStorage("library-layout") private var layout: LibraryLayout = .grid
    @State private var showingImporter = false
    @State private var showingAdvancedFilter = false
    @State private var showingScanner = false
    @State private var addMenuExpanded = false
    @State private var showingWishlistReview = false
    @State private var previewBook: DiscoveryBook?
    @State private var showingDuplicateReview = false
    @State private var selectedTab: AppTab = .library
    @FocusState private var searchFocused: Bool
    @State private var bookToDelete: Book?
    @State private var physicalSessionBook: Book?
    @State private var finishedBook: Book?
    @State private var bookToReview: Book?
    @State private var shelfToDelete: Shelf?
    @State private var shelfNaming: ShelfNaming?
    @State private var shelfName = ""
    @State private var selecting = false
    @State private var selectedBookIds: Set<String> = []
    @State private var confirmingBulkDelete = false
    @State private var readerJump: Locator?
    // Navigate by ID: a Book value changes as soon as it's opened (progress,
    // last-opened date), which SwiftUI would treat as a different destination.
    @State private var path: [Route] = []

    private enum Route: Hashable {
        case reader(String, initialLocation: Locator? = nil)
        case details(String, fromReader: Bool)
        case author(String)
        case genre(BookGenre)
        case tag(String)
        case discover
        case mood(BookMood, isSurprise: Bool)
    }

    private enum ShelfNaming {
        case create(adding: [Book])
        case rename(Shelf)

        var title: String {
            switch self {
            case .create: "New Shelf"
            case .rename: "Rename Shelf"
            }
        }
    }

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 20, alignment: .top)]

    private var libraryColumns: [GridItem] {
        layout == .card ? [GridItem(.flexible())] : columns
    }

    /// Book with an active voice session (playing, paused, or starting),
    /// for the session card above the tab bar. Nil hides the card.
    private var voiceSessionBook: Book? {
        switch voice.state {
        case .playing, .paused, .downloading:
            guard let bookID = voice.bookID else { return nil }
            return model.books.first { $0.id == bookID }
        case .idle, .failed:
            return nil
        }
    }

    private var canReviewWishlistMatches: Bool {
        !model.wishlistSuggestions.isEmpty && path.isEmpty && !showingImporter &&
            finishedBook == nil && bookToReview == nil && model.errorMessage == nil
    }

    private var canReviewDuplicates: Bool {
        !model.duplicateSuggestions.isEmpty && path.isEmpty && !showingImporter && !showingScanner &&
            !showingWishlistReview && finishedBook == nil && bookToReview == nil && model.errorMessage == nil
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                rootContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .overlay {
                        if addMenuExpanded {
                            Color.black.opacity(0.4)
                                .ignoresSafeArea()
                                .onTapGesture {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { addMenuExpanded = false }
                                }
                        }
                    }
                if let sessionBook = voiceSessionBook {
                    VoiceSessionCard(
                        book: sessionBook,
                        coverURL: model.coverURL(for: sessionBook),
                        chapterTitle: voice.chapterTitle,
                        state: voice.state,
                        onOpen: { path = [.reader(sessionBook.id)] },
                        onTogglePlayPause: { voice.togglePlayPause() },
                        onSkip: { seconds in voice.skip(seconds: seconds) },
                        onStop: { voice.stop() }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if selecting {
                    selectionBar
                } else {
                    AppNavigationBar(selection: $selectedTab, addExpanded: addMenuExpanded) {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            searchFocused = false
                            addMenuExpanded.toggle()
                        }
                    }
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: voiceSessionBook?.id)
            .background(AppPalette.background)
            .foregroundStyle(AppPalette.text)
            .toolbarBackground(AppPalette.background, for: .navigationBar)
            // No header on Books/Stats — the tab label already says it.
            // The bar only appears for Settings, or while selecting books.
            .navigationTitle(selecting ? "\(selectedBooks.count) Selected" : selectedTab.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(selectedTab == .settings || selecting ? .visible : .hidden, for: .navigationBar)
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") {
                            searchFocused = false
                            selectedBookIds = []
                            selecting = false
                        }
                    }
                }
                if selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        let allSelected = selectedBooks.count == model.visibleBooks.count && !selectedBooks.isEmpty
                        Button(allSelected ? "Deselect All" : "Select All") {
                            selectedBookIds = allSelected ? [] : Set(model.visibleBooks.map(\.id))
                        }
                    }
                }
            }
            .navigationDestination(for: Route.self, destination: destination)
            .onChange(of: model.pendingContinueBookId) { _ in openPendingContinueBook() }
            .onChange(of: model.loaded) { _ in openPendingContinueBook() }
            .sheet(isPresented: $showingAdvancedFilter) {
                AdvancedFilterSheet(model: model)
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.epub, .pdf],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls): model.importFiles(urls)
                case .failure(let error): model.errorMessage = error.localizedDescription
                }
            }
            .confirmationDialog(
                "Delete “\(bookToDelete?.title ?? "")”?",
                isPresented: Binding(get: { bookToDelete != nil }, set: { if !$0 { bookToDelete = nil } }),
                titleVisibility: .visible,
                presenting: bookToDelete
            ) { book in
                Button("Delete Book", role: .destructive) { model.delete(book) }
            } message: { _ in
                Text("The book and your reading position will be removed from this device.")
            }
            .confirmationDialog(
                "Delete \(bookCount(selectedBooks.count))?",
                isPresented: $confirmingBulkDelete,
                titleVisibility: .visible
            ) {
                Button("Delete \(bookCount(selectedBooks.count))", role: .destructive) {
                    model.delete(selectedBooks)
                    endSelecting()
                }
            } message: {
                Text("These books and your reading positions will be removed from this device.")
            }
            .confirmationDialog(
                "Delete the “\(shelfToDelete?.name ?? "")” shelf?",
                isPresented: Binding(get: { shelfToDelete != nil }, set: { if !$0 { shelfToDelete = nil } }),
                titleVisibility: .visible,
                presenting: shelfToDelete
            ) { shelf in
                Button("Delete Shelf", role: .destructive) { model.delete(shelf) }
            } message: { _ in
                Text("Its books stay in your library.")
            }
            .alert(
                shelfNaming?.title ?? "",
                isPresented: Binding(get: { shelfNaming != nil }, set: { if !$0 { shelfNaming = nil } })
            ) {
                TextField("Shelf name", text: $shelfName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { saveShelfName() }
                    .disabled(Shelf.cleanName(shelfName).isEmpty)
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
            .personalReview(finishedBook: $finishedBook, bookToReview: $bookToReview)
            .onChange(of: canReviewWishlistMatches) { showingWishlistReview = $0 }
            .sheet(isPresented: $showingWishlistReview) {
                if let suggestion = model.wishlistSuggestions.first {
                    WishlistImportReview(suggestion: suggestion) { savedBookID in
                        try await model.resolveWishlistSuggestion(suggestion, savedBookID: savedBookID)
                    }
                    .id(suggestion.id)
                    .interactiveDismissDisabled()
                }
            }
            .sheet(item: $previewBook) { book in
                DiscoveryBookPreview(book: book)
                    .environmentObject(model.environment)
            }
            .onChange(of: canReviewDuplicates) { showingDuplicateReview = $0 }
            .overlay {
                if showingDuplicateReview, let suggestion = model.duplicateSuggestions.first {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .overlay {
                            DuplicateImportReview(suggestion: suggestion, coverURL: model.coverURL(for: suggestion.existingBook)) { merge in
                                try await model.resolveDuplicateSuggestion(suggestion, merge: merge)
                            }
                            .id(suggestion.id)
                            .padding(32)
                        }
                }
            }
            .overlay(alignment: .bottom) {
                if addMenuExpanded {
                    HStack(spacing: 32) {
                        addMenuButton(icon: "barcode.viewfinder", label: "Scan") {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { addMenuExpanded = false }
                            showingScanner = true
                        }
                        addMenuButton(icon: "doc.badge.plus", label: "Import") {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { addMenuExpanded = false }
                            showingImporter = true
                        }
                    }
                    .padding(.bottom, voiceSessionBook == nil ? 86 : 158)
                    .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
                }
            }
            .fullScreenCover(isPresented: $showingScanner) {
                ISBNScannerScreen(isPresented: $showingScanner) { isbn in
                    model.importPhysicalBook(isbn: isbn)
                }
            }
            .fullScreenCover(item: $physicalSessionBook) { book in
                PhysicalReadingSessionScreen(book: book, coverURL: model.coverURL(for: book),
                                             database: model.environment.database) { finished in
                    // Let the cover finish dismissing before the review sheet.
                    Task {
                        try? await Task.sleep(for: .milliseconds(500))
                        finishedBook = finished
                    }
                }
            }
        }
    }

    private func addMenuButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(.subheadline, weight: .semibold))
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .foregroundStyle(.white)
                .background(AppPalette.addButtonFill, in: Capsule())
                .overlay(Capsule().strokeBorder(AppPalette.addButtonEdge, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    /// Continue Reading widget tap: straight to the last opened page
    /// (reader for files, stopwatch sheet for fileless books).
    private func openPendingContinueBook() {
        guard model.loaded, let bookId = model.pendingContinueBookId,
              let book = model.books.first(where: { $0.id == bookId }) else { return }
        model.pendingContinueBookId = nil
        selectedTab = .library
        if book.format.isFileless {
            path = []
            physicalSessionBook = book
        } else {
            path = [.reader(book.id)]
        }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case .reader(let id, let initialLocation):
            if let book = model.books.first(where: { $0.id == id }) {
                ReaderScreen(book: book, environment: model.environment, initialLocation: initialLocation,
                             readerJump: Binding(
                                get: { path.last == route ? readerJump : nil },
                                set: { readerJump = $0 }
                             )) {
                    path.append(.details(book.id, fromReader: true))
                }
                .id(book.id)
            }
        case .details(let id, let fromReader):
            if let book = model.books.first(where: { $0.id == id }) {
                BookDetailsScreen(book: book, coverURL: model.coverURL(for: book),
                                  fromReader: fromReader, libraryBooks: model.books) {
                    guard path.last == route else { return }
                    if book.format.isFileless {
                        physicalSessionBook = book
                    } else if fromReader {
                        path.removeLast()
                    } else {
                        path[path.count - 1] = .reader(book.id)
                    }
                } onDeleted: {
                    selectedTab = .library
                    path.removeAll()
                } onOpenBook: { id in
                    path.append(.details(id, fromReader: false))
                } onOpenAuthor: { author in
                    path.append(.author(author))
                } onOpenGenre: { genre in
                    path.append(.genre(genre))
                } onOpenTag: { tag in
                    path.append(.tag(tag))
                } onOpenLocation: { location in
                    guard path.last == route else { return }
                    if fromReader {
                        readerJump = location
                        path.removeLast()
                    } else {
                        path.append(.reader(book.id, initialLocation: location))
                    }
                }
            }
        case .author(let author):
            authorBooks(author)
        case .genre(let genre):
            genreBooks(genre)
        case .tag(let tag):
            tagBooks(tag)
        case .discover:
            DiscoverBooksScreen(library: model.books)
        case .mood(let mood, let isSurprise):
            MoodBooksScreen(mood: mood, isSurprise: isSurprise, library: model.books)
        }
    }

    private struct FilteredResults<Content: View>: View {
        @State private var query = ""
        @FocusState private var searchFocused: Bool
        @ViewBuilder let content: (Binding<String>, FocusState<Bool>.Binding) -> Content

        var body: some View {
            content($query, $searchFocused)
        }
    }

    private func authorBooks(_ author: String) -> some View {
        FilteredResults { query, focus in
            let books = model.books.filter {
                $0.author.trimmingCharacters(in: .whitespacesAndNewlines)
                    .localizedCaseInsensitiveCompare(author.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            }
            let matches = books.matching(query.wrappedValue).sorted(by: model.sort)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    searchField(query: query, focus: focus)
                    sortMenu(isWishlist: false, disabled: books.isEmpty)
                }
                .modifier(LibrarySearchRowSpacing())

                ScrollView {
                    if matches.isEmpty {
                        Text(books.isEmpty ? "No books by this author." : "No books match “\(query.wrappedValue)”.")
                            .foregroundStyle(AppPalette.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    bookResults(matches, allowsSelection: false)
                }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("author-results")
            }
        }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .toolbarBackground(AppPalette.background, for: .navigationBar)
        .navigationTitle(author)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func genreBooks(_ genre: BookGenre) -> some View {
        FilteredResults { query, focus in
            let books = model.books.filter { $0.genres.contains(genre) }
            let matches = books.matching(query.wrappedValue).sorted(by: model.sort)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    searchField(query: query, focus: focus)
                    sortMenu(isWishlist: false, disabled: books.isEmpty)
                }
                .modifier(LibrarySearchRowSpacing())

                ScrollView {
                    if matches.isEmpty {
                        Text(books.isEmpty ? "No books in this genre." : "No books match “\(query.wrappedValue)”.")
                            .foregroundStyle(AppPalette.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    bookResults(matches, allowsSelection: false)
                }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("genre-results")
            }
        }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .toolbarBackground(AppPalette.background, for: .navigationBar)
        .navigationTitle(genre.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func tagBooks(_ tag: String) -> some View {
        FilteredResults { query, focus in
            let books = model.books.filter { $0.tags.contains(tag) }
            let matches = books.matching(query.wrappedValue).sorted(by: model.sort)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    searchField(query: query, focus: focus)
                    sortMenu(isWishlist: false, disabled: books.isEmpty)
                }
                .modifier(LibrarySearchRowSpacing())

                ScrollView {
                    if matches.isEmpty {
                        Text(books.isEmpty ? "No books with this tag." : "No books match \u{201C}\(query.wrappedValue)\u{201D}.")
                            .foregroundStyle(AppPalette.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                    bookResults(matches, allowsSelection: false)
                }
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("tag-results")
            }
        }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .toolbarBackground(AppPalette.background, for: .navigationBar)
        .navigationTitle(tag)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    private func bookResults(_ books: [Book], allowsSelection: Bool) -> some View {
        let isSelecting = allowsSelection && selecting
        return LazyVGrid(columns: libraryColumns, spacing: layout == .card ? 12 : 28) {
            ForEach(books) { book in
                if layout == .card {
                    bookCard(book, isSelecting: isSelecting)
                } else if isSelecting {
                    selectableBook(book)
                } else {
                    bookLink(book)
                }
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 24)
    }

    /// Library search results: keyword matches, then semantic mood/theme
    /// matches. Headers appear only when the semantic section has results;
    /// otherwise this is the plain library grid.
    private var showsMoodThemeSection: Bool {
        !model.moodThemeBooks.isEmpty
    }

    @ViewBuilder private var searchResults: some View {
        if !showsMoodThemeSection {
            if model.submittedQuery != nil && !model.titleAuthorBooks.isEmpty {
                searchSectionHeader("Title & Author")
            }
            bookResults(model.titleAuthorBooks, allowsSelection: true)
        } else {
            if !model.titleAuthorBooks.isEmpty {
                searchSectionHeader("Title & Author")
                bookResults(model.titleAuthorBooks, allowsSelection: true)
            }
            searchSectionHeader("Mood & Themes")
            bookResults(model.moodThemeBooks, allowsSelection: true)
        }
        moreResultsSection
    }

    /// External catalog results, only after submit. Follows the same
    /// grid/card layout as the local sections above it.
    @ViewBuilder private var moreResultsSection: some View {
        if model.submittedQuery != nil {
            searchSectionHeader("More Results")
            if model.searchingExternal {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else if model.moreResults.isEmpty {
                Text(model.externalSearchFailed
                     ? "Couldn’t load more results."
                     : "No more results for “\(model.query)”.")
                    .foregroundStyle(AppPalette.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                LazyVGrid(columns: libraryColumns, spacing: layout == .card ? 12 : 28) {
                    ForEach(model.moreResults) { book in
                        Button { previewBook = book } label: {
                            if layout == .card {
                                moreResultCard(book)
                            } else {
                                moreResultGridCell(book)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("more-result-\(book.id)")
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 24)
            }
        }
    }

    private func moreResultRating(_ book: DiscoveryBook) -> some View {
        Group {
            if let rating = book.communityRating?.average, let count = book.communityRating?.count, count > 0 {
                Text("\(Image(systemName: "star.fill")) \(rating.formatted(.number.precision(.fractionLength(1)))) (\(count.formatted(.number.notation(.compactName))))")
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            } else {
                Text("No ratings")
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            }
        }
    }

    private func moreResultGridCell(_ book: DiscoveryBook) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            DiscoveryCover(book: book)
            moreResultRating(book)
        }
        .contentShape(Rectangle())
    }

    private func moreResultCard(_ book: DiscoveryBook) -> some View {
        HStack(alignment: .top, spacing: 12) {
            DiscoveryCover(book: book).frame(width: 80)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppPalette.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !book.author.isEmpty {
                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(AppPalette.secondaryText)
                        .lineLimit(1)
                }
                moreResultRating(book)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .modifier(BookCardSurface())
        .contentShape(Rectangle())
    }

    private func searchSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(AppPalette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.top, 16)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var rootContent: some View {
        switch selectedTab {
        case .library:
            VStack(spacing: 0) {
                librarySearch
                statusBar
                if model.filter == .wishlist {
                    importStatus
                    WishlistView(query: model.query, sort: model.sort)
                } else if model.loaded && model.books.isEmpty {
                    EmptyLibraryView { showingImporter = true }
                } else {
                    if !model.shelfList.shelves.isEmpty {
                        shelfBar
                    }
                    ScrollView {
                        importStatus
                        if model.activeShelf != nil && model.booksOnActiveShelf.isEmpty {
                            emptyFilteredState(
                                layout == .card
                                    ? "No books on this shelf yet. Use a book’s three-dot menu to add it."
                                    : "No books on this shelf yet. Touch and hold a book to add it.",
                                actionTitle: "Show All Books"
                            ) { model.select(nil) }
                        } else if model.advancedFilter.isActive && model.visibleBooks.isEmpty {
                            emptyFilteredState("No books match these filters.") { clearFilters() }
                        } else if model.genreFilter != .all && model.visibleBooks.isEmpty {
                            emptyFilteredState("No books match this genre filter.") { clearFilters() }
                        } else if !model.query.isEmpty && model.visibleBooks.isEmpty && model.submittedQuery == nil {
                            emptyFilteredState("No books match “\(model.query)”.") { clearFilters() }
                        } else if let status = model.readingStatusFilter, model.visibleBooks.isEmpty {
                            emptyFilteredState("No books with the \(status.label) status.") { clearFilters() }
                        }
                        searchResults
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .modifier(AlwaysBounceVertical())
                    .accessibilityIdentifier("library-scroll")
                }
            }
        case .home:
            homeContent
        case .stats:
            LibraryStatsView(books: model.books, coverURL: model.coverURL(for:), database: model.environment.database)
        case .settings:
            AppSettingsView()
        }
    }

    /// Filtered empty state with a one-tap way back to the full list.
    private func emptyFilteredState(_ message: String, actionTitle: String = "Clear Filters", action: @escaping () -> Void) -> some View {
        VStack(spacing: 14) {
            Text(message)
                .foregroundStyle(AppPalette.secondaryText)
                .multilineTextAlignment(.center)
            Button(actionTitle, action: action)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppPalette.onAccent)
                .padding(.horizontal, 16)
                .frame(minHeight: 38)
                .background(AppPalette.accent, in: Capsule())
                .buttonStyle(.plain)
                .accessibilityIdentifier("clear-filters")
        }
        .padding(.horizontal)
        .padding(.top, 40)
        .frame(maxWidth: .infinity)
    }

    /// Resets every active constraint — search, status, genre, shelf —
    /// since any combination of them can produce the empty state.
    private func clearFilters() {
        searchFocused = false
        model.query = ""
        model.filter = .all
        model.genreFilter = .all
        model.advancedFilter = AdvancedFilter()
        model.select(nil)
    }

    private var homeContent: some View {
        let books = model.books
            .filter { $0.readingStatus == .reading }
            .sorted {
                let first = $0.lastOpenedAt ?? .distantPast
                let second = $1.lastOpenedAt ?? .distantPast
                return first == second ? $0.addedAt > $1.addedAt : first > second
            }
            .prefix(3)
        let inset: CGFloat = 16

        return GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    importStatus
                    HomeReadingStreak(database: model.environment.database)
                    if !books.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Continue Reading")
                                .font(.system(.title2, design: .serif).weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                            continueReadingRow(books, width: geometry.size.width - 2 * inset)
                        }
                    } else if model.loaded && model.importing.isEmpty {
                        if model.books.isEmpty {
                            EmptyLibraryView { showingImporter = true }
                        } else {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Nothing in progress")
                                    .font(.system(.title2, design: .serif).weight(.semibold))
                                    .accessibilityAddTraits(.isHeader)
                                Button("Browse Books") { selectedTab = .library }
                                    .buttonStyle(AppPrimaryButtonStyle())
                            }
                        }
                    }
                    if model.loaded {
                        HomeDiscoverSection(library: model.books) {
                            path.append(.discover)
                        }
                        HomeMoodSection(library: model.books) { mood, isSurprise in
                            path.append(.mood(mood, isSurprise: isSurprise))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, inset)
                .padding(.vertical)
            }
            .accessibilityIdentifier("home-scroll")
        }
    }

    private func continueReadingRow(_ books: ArraySlice<Book>, width: CGFloat) -> some View {
        let spacing: CGFloat = 12
        let nextCardPeek: CGFloat = 20
        let cardWidth = books.count == 1 ? width : width - spacing - nextCardPeek
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: spacing) {
                ForEach(books) { book in
                    VStack(alignment: .leading, spacing: 0) {
                        if book.format.isFileless {
                            Button { physicalSessionBook = book } label: {
                                cardCell(book, showsProgressRating: false)
                            }
                            .buttonStyle(.plain)
                        } else {
                            NavigationLink(value: Route.reader(book.id)) {
                                cardCell(book, showsProgressRating: false)
                            }
                            .buttonStyle(.plain)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HomeReadingDates(book: book, database: model.environment.database)
                            Menu {
                                ReadingStatusOptions(current: book.readingStatus) { status in
                                    model.setReadingStatus(status, for: [book]) { finishedBook = $0 }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text("Change Status")
                                    Image(systemName: "chevron.down")
                                        .font(.caption2)
                                        .accessibilityHidden(true)
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppPalette.accent)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .menuOrder(.fixed)
                            .accessibilityLabel("Change Status for \(book.title)")
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                    }
                    .frame(width: min(440, max(0, cardWidth)))
                    .modifier(BookCardSurface())
                }
            }
        }
        .accessibilityIdentifier("continue-reading-scroll")
    }

    /// Sort and layout behind one button; status lives in the chip row
    /// under search, so this menu stays short.
    private func controlsMenu(isWishlist: Bool, disabled: Bool) -> some View {
        let sortOptions = LibrarySort.allCases.filter { !isWishlist || ($0 != .recent && $0 != .rating) }
        let sortSelection = Binding(
            get: { sortOptions.contains(model.sort) ? model.sort : .added },
            set: { model.sort = $0 }
        )
        return Menu {
            Section("Sort By") {
                Picker("Sort By", selection: sortSelection) {
                    ForEach(sortOptions) { sort in
                        Text(isWishlist && sort == .added ? "Recently Saved" : sort.label).tag(sort)
                    }
                }
            }
            if !isWishlist {
                Section("Layout") {
                    ForEach(LibraryLayout.allCases, id: \.self) { option in
                        Button {
                            layout = option
                        } label: {
                            if layout == option {
                                Label(option.rawValue, systemImage: "checkmark")
                            } else {
                                Text(option.rawValue)
                            }
                        }
                        .accessibilityAddTraits(layout == option ? .isSelected : [])
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.title3)
                .frame(width: 48, height: 48)
                .foregroundStyle(.primary)
                .modifier(LibraryControlSurface())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Sort and layout")
        .disabled(disabled)
    }

    /// Status filter as visible chips under search — the primary way to
    /// slice the list, so it isn't buried in a menu.
    private var statusBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    statusChip("All", filter: .all)
                    statusChip(ReadingStatus.reading.label, filter: .status(.reading))
                    statusChip(ReadingStatus.finished.label, filter: .status(.finished))
                    statusChip(ReadingStatus.tbr.label, filter: .status(.tbr))
                    statusChip(ReadingStatus.dnf.label, filter: .status(.dnf))
                    statusChip("Wishlist", filter: .wishlist)
                }
                .padding(.leading)
                .padding(.vertical, 1)
            }
            if model.filter != .wishlist {
                Rectangle()
                    .fill(AppPalette.border)
                    .frame(width: 1, height: 17)
                    .accessibilityHidden(true)
                genreMenu
                    .padding(.trailing)
            }
        }
        .padding(.bottom, 10)
    }

    private func statusChip(_ title: String, filter: LibraryFilter) -> some View {
        let selected = model.filter == filter
        return Button {
            searchFocused = false
            if filter == .wishlist && selecting { endSelecting() }
            model.filter = filter
        } label: {
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(selected ? AppPalette.onAccent : AppPalette.text)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(selected ? AppPalette.accent : AppPalette.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(selected ? Color.clear : AppPalette.border))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("status-\(title.lowercased())")
    }

    private var librarySearch: some View {
        HStack(spacing: 12) {
            searchField(query: $model.query, focus: $searchFocused) {
                model.submitExternalSearch()
            }
            let isWishlist = model.filter == .wishlist
            if !isWishlist {
                Button { showingAdvancedFilter = true } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.title3)
                        .frame(width: 48, height: 48)
                        .foregroundStyle(.primary)
                        .modifier(LibraryControlSurface())
                        .overlay(alignment: .topTrailing) {
                            if model.advancedFilter.activeCount > 0 {
                                Text("\(model.advancedFilter.activeCount)")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(AppPalette.onAccent)
                                    .frame(minWidth: 18, minHeight: 18)
                                    .background(AppPalette.accent, in: Circle())
                                    .offset(x: 4, y: -4)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Filters")
                .accessibilityIdentifier("advanced-filter")
                .disabled(model.books.isEmpty)
            }
            controlsMenu(isWishlist: isWishlist, disabled: !isWishlist && model.books.isEmpty)
        }
        .modifier(LibrarySearchRowSpacing())
    }

    private func searchField(query: Binding<String>, focus: FocusState<Bool>.Binding,
                             onSubmit: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Title, author, or mood", text: query)
                .focused(focus)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit {
                    focus.wrappedValue = false
                    onSubmit?()
                }
                .accessibilityIdentifier("library-search")
            if !query.wrappedValue.isEmpty {
                Button { query.wrappedValue = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
        .foregroundStyle(.primary)
        .modifier(LibraryControlSurface())
    }

    /// Sort/layout menu for author/genre/tag lists, where the status
    /// filter doesn't apply.
    private func sortMenu(isWishlist: Bool, disabled: Bool) -> some View {
        let sortOptions = LibrarySort.allCases.filter { !isWishlist || ($0 != .recent && $0 != .rating) }
        let sortSelection = Binding(
            get: { sortOptions.contains(model.sort) ? model.sort : .added },
            set: { model.sort = $0 }
        )
        return Menu {
            Picker("Sort By", selection: sortSelection) {
                ForEach(sortOptions) { sort in
                    Text(isWishlist && sort == .added ? "Recently Saved" : sort.label).tag(sort)
                }
            }
            if !isWishlist {
                Divider()
                ForEach(LibraryLayout.allCases, id: \.self) { option in
                    Button {
                        layout = option
                    } label: {
                        if layout == option {
                            Label(option.rawValue, systemImage: "checkmark")
                        } else {
                            Text(option.rawValue)
                        }
                    }
                    .accessibilityAddTraits(layout == option ? .isSelected : [])
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.title3)
                .frame(width: 48, height: 48)
                .foregroundStyle(.primary)
                .modifier(LibraryControlSurface())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Sort")
        .disabled(disabled)
    }

    private var genreMenu: some View {
        let counts = model.genreCounts
        let selected = model.genreFilter
        let isFiltered = selected != .all
        let genres = BookGenre.allCases
            .map(LibraryGenreFilter.genre)
            .filter { counts[$0] != nil || $0 == selected }
            .sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }

        return Menu {
            Picker("Genres", selection: $model.genreFilter) {
                Text("All Genres (\(counts[.all, default: 0].formatted()))").tag(LibraryGenreFilter.all)
                ForEach(genres, id: \.self) { genre in
                    Text("\(genre.label) (\(counts[genre, default: 0].formatted()))").tag(genre)
                }
                if counts[.unclassified] != nil || selected == .unclassified {
                    Text("\(LibraryGenreFilter.unclassified.label) (\(counts[.unclassified, default: 0].formatted()))")
                        .tag(LibraryGenreFilter.unclassified)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(isFiltered ? selected.label : "Genres")
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Genres")
        .accessibilityValue(selected.label)
        .accessibilityIdentifier("library-genres")
        .font(.footnote.weight(.medium))
        .foregroundStyle(isFiltered ? AppPalette.onAccent : AppPalette.text)
        .background {
            Capsule()
                .fill(isFiltered ? AppPalette.accent : AppPalette.surface)
                .overlay(Capsule().strokeBorder(isFiltered ? Color.clear : AppPalette.border))
                .frame(height: 34)
        }
    }

    /// Shelf chips, shown only once a shelf exists. Creating the first
    /// shelf happens from a book's menu or the selection bar.
    private var shelfBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    shelfChip("All Books", count: model.books.count, id: "all", selected: model.activeShelf == nil) {
                        model.select(nil)
                    }
                    ForEach(model.shelfList.shelves) { shelf in
                        shelfChip(shelf.name, count: model.shelfList.count(on: shelf.id), id: shelf.name, selected: model.activeShelf == shelf) {
                            model.select(shelf)
                        }
                    }
                    Button { nameShelf(.create(adding: [])) } label: {
                        Label("New Shelf", systemImage: "plus")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AppPalette.secondaryText)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .overlay(Capsule().strokeBorder(AppPalette.border, style: StrokeStyle(lineWidth: 1, dash: [4])))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal)
                .padding(.vertical, 1)
            }
            if let shelf = model.activeShelf {
                Menu {
                    Button { nameShelf(.rename(shelf)) } label: {
                        Label("Rename Shelf", systemImage: "pencil")
                    }
                    Button(role: .destructive) { shelfToDelete = shelf } label: {
                        Label("Delete Shelf", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 34, height: 34)
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Shelf Options")
                .padding(.trailing)
            }
        }
        .padding(.bottom, 14)
    }

    private func shelfChip(_ title: String, count: Int, id: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).lineLimit(1)
                Text(count.formatted()).monospacedDigit().opacity(0.7)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(selected ? AppPalette.onAccent : AppPalette.text)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(selected ? AppPalette.accent : AppPalette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Color.clear : AppPalette.border))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(count) \(count == 1 ? "book" : "books")")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("shelf-\(id)")
    }

    private func nameShelf(_ naming: ShelfNaming) {
        searchFocused = false
        if case .rename(let shelf) = naming { shelfName = shelf.name } else { shelfName = "" }
        shelfNaming = naming
    }

    private func saveShelfName() {
        switch shelfNaming {
        case .create(let books):
            model.createShelf(named: shelfName, adding: books)
            if selecting && !books.isEmpty { endSelecting() }
        case .rename(let shelf): model.rename(shelf, to: shelfName)
        case nil: break
        }
    }

    /// Only books still in view count, so a search or shelf change can't act on books you can't see.
    private var selectedBooks: [Book] {
        model.visibleBooks.filter { selectedBookIds.contains($0.id) }
    }

    private func bookCount(_ count: Int) -> String {
        count == 1 ? "1 Book" : "\(count) Books"
    }

    private func endSelecting() {
        selecting = false
        selectedBookIds = []
    }

    private func selectableBook(_ book: Book, layout: LibraryLayout = .grid) -> some View {
        let selected = selectedBookIds.contains(book.id)
        return Button {
            if selected { selectedBookIds.remove(book.id) } else { selectedBookIds.insert(book.id) }
        } label: {
            if layout == .card {
                cardCell(book, selected: selected)
            } else {
                BookCell(book: book, coverURL: model.coverURL(for: book), selected: selected)
            }
        }
        .buttonStyle(.plain)
    }

    /// Replaces the tab bar while selecting books.
    private var selectionBar: some View {
        let books = selectedBooks
        return HStack(spacing: 0) {
            Menu {
                ReadingStatusOptions { status in
                    model.setReadingStatus(status, for: books) { finishedBook = $0 }
                    endSelecting()
                }
            } label: {
                selectionAction("Change Status", systemImage: "checklist")
            }
            Menu {
                ForEach(model.shelfList.shelves) { shelf in
                    Button(shelf.name) {
                        model.add(books, to: shelf)
                        endSelecting()
                    }
                }
                Button { nameShelf(.create(adding: books)) } label: {
                    Label("New Shelf…", systemImage: "plus")
                }
            } label: {
                selectionAction("Add to Shelf", systemImage: "books.vertical")
            }
            if let shelf = model.activeShelf {
                Button {
                    model.remove(books, from: shelf)
                    endSelecting()
                } label: {
                    selectionAction("Remove from Shelf", systemImage: "minus.circle")
                }
            }
            Button(role: .destructive) { confirmingBulkDelete = true } label: {
                selectionAction("Delete", systemImage: "trash")
                    .foregroundStyle(AppPalette.error)
            }
        }
        .disabled(books.isEmpty)
        .opacity(books.isEmpty ? 0.4 : 1)
        .padding(.vertical, 8)
        .background(AppPalette.surface, ignoresSafeAreaEdges: .bottom)
    }

    private func selectionAction(_ title: String, systemImage: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 20))
                .frame(height: 25)
            Text(title).font(.caption2)
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .contentShape(Rectangle())
    }

    private func bookLink(_ book: Book) -> some View {
        Group {
            if book.format.isFileless {
                Button { showDetails(for: book) } label: {
                    BookCell(book: book, coverURL: model.coverURL(for: book))
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: Route.reader(book.id)) {
                    BookCell(book: book, coverURL: model.coverURL(for: book))
                }
                .buttonStyle(.plain)
            }
        }
        .contextMenu { bookActions(book) }
        .accessibilityAction(named: "Book Details") { showDetails(for: book) }
    }

    private func bookCard(_ book: Book, isSelecting: Bool) -> some View {
        VStack(spacing: 0) {
            if isSelecting {
                selectableBook(book, layout: .card)
            } else {
                ZStack(alignment: .topTrailing) {
                    if book.format.isFileless {
                        Button { showDetails(for: book) } label: { cardCell(book, showsMenu: true) }
                            .buttonStyle(.plain)
                    } else {
                        NavigationLink(value: Route.reader(book.id)) {
                            cardCell(book, showsMenu: true)
                        }
                        .buttonStyle(.plain)
                    }

                    Menu { bookActions(book, includesDetails: false) } label: {
                        Image(systemName: "ellipsis")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel("More actions for \(book.title)")
                }

                HStack(spacing: 8) {
                    if book.format.isFileless {
                        Button { physicalSessionBook = book } label: {
                            Label(book.readingStatus == .reading ? "Continue Reading" : "Read Book", systemImage: "book")
                        }
                        .buttonStyle(LibraryCardActionStyle(outlined: false))
                    } else {
                        NavigationLink(value: Route.reader(book.id)) {
                            Label(book.readingStatus == .reading ? "Continue Reading" : "Read Book", systemImage: "book")
                        }
                        .buttonStyle(LibraryCardActionStyle(outlined: false))
                    }

                    Button { showDetails(for: book) } label: {
                        Label("Book Details", systemImage: "info.circle")
                    }
                    .buttonStyle(LibraryCardActionStyle(outlined: true))
                }
                .multilineTextAlignment(.center)
                .padding([.horizontal, .bottom], 12)
            }
        }
        .modifier(BookCardSurface())
    }

    @ViewBuilder private func cardCell(
        _ book: Book, showsProgressRating: Bool = true, showsMenu: Bool = false, selected: Bool? = nil
    ) -> some View {
        let cell = { (footer: BookCardFooter) in
            BookCell(book: book, coverURL: model.coverURL(for: book), cardFooter: footer,
                     showsProgressRating: showsProgressRating, showsMenu: showsMenu, selected: selected)
        }

        switch book.readingStatus {
        case .tbr:
            cell(.notStarted)
        case .reading:
            BookCardReadingTime(
                book: book,
                fileURL: model.environment.storage.url(for: book.fileName)
            ) { timeLeft in
                cell(.reading(timeLeft: timeLeft))
            }
        case .finished, .dnf:
            cell(.rating(status: book.readingStatus))
        }
    }

    @ViewBuilder private func bookActions(_ book: Book, includesDetails: Bool = true) -> some View {
        if includesDetails {
            Button { showDetails(for: book) } label: {
                Label("Book Details", systemImage: "info.circle")
            }
        }
        if !selecting {
            Button {
                searchFocused = false
                selectedBookIds = [book.id]
                selecting = true
            } label: {
                Label("Select", systemImage: "checkmark.circle")
            }
        }
        Menu {
            ReadingStatusOptions(current: book.readingStatus) { status in
                model.setReadingStatus(status, for: [book]) { finishedBook = $0 }
            }
        } label: {
            Label("Change Status", systemImage: "checklist")
        }
        Menu {
            ForEach(model.shelfList.shelves) { shelf in
                Button { model.toggle(book, on: shelf) } label: {
                    if model.shelfList.isBook(book.id, on: shelf.id) {
                        Label(shelf.name, systemImage: "checkmark")
                    } else {
                        Text(shelf.name)
                    }
                }
            }
            Button { nameShelf(.create(adding: [book])) } label: {
                Label("New Shelf…", systemImage: "plus")
            }
        } label: {
            Label("Shelves", systemImage: "books.vertical")
        }
        Button(role: .destructive) { bookToDelete = book } label: {
            Label("Delete Book", systemImage: "trash")
        }
    }

    private func showDetails(for book: Book) {
        searchFocused = false
        path.append(.details(book.id, fromReader: false))
    }

    @ViewBuilder private var importStatus: some View {
        if !model.importing.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                Text(model.importing.count == 1 ? "Adding \(model.importing[0])…" : "Adding \(model.importing.count) books…")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.secondaryText)
            }
            .padding(.vertical, 8)
        }
    }
}

struct ReadingStatusOptions: View {
    var current: ReadingStatus? = nil
    let onSelect: (ReadingStatus) -> Void

    var body: some View {
        ForEach(ReadingStatus.allCases) { status in
            Button {
                onSelect(status)
            } label: {
                if status == current {
                    Label(status.label, systemImage: "checkmark")
                } else {
                    Text(status.label)
                }
            }
        }
    }
}

/// Lets the list drag even when content is short, so swipe-down keyboard
/// dismissal always engages.
private struct AlwaysBounceVertical: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.scrollBounceBehavior(.always, axes: .vertical)
        } else {
            content
        }
    }
}

/// Keep the original system glass/pill treatment after moving the controls.
private struct LibrarySearchRowSpacing: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom, 10)
    }
}

private struct LibraryControlSurface: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

struct BookCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        content
            .background(AppPalette.surface, in: shape)
            .overlay {
                shape.strokeBorder(AppPalette.border)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct LibraryCardActionStyle: ButtonStyle {
    let outlined: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        configuration.label
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(AppPalette.accent)
            .background(outlined ? .clear : AppPalette.accent.opacity(0.12), in: shape)
            .overlay(shape.strokeBorder(outlined ? AppPalette.border : .clear))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(shape)
    }
}

private struct BookCardReadingTime<Content: View>: View {
    let book: Book
    let fileURL: URL
    @ViewBuilder let content: (String) -> Content
    @AppStorage(ReaderSettings.readingSpeedStorageKey) private var readingSpeed = ReaderSettings.defaultReadingSpeed
    @State private var readingIndex: EPUBReadingIndex?
    @State private var pdfPageCount: Int?
    @State private var isIndexing = true

    private var timeLeft: String {
        let progress = min(1, max(0, book.progression))
        if progress == 1 { return "0 min left" }
        let words: Double
        if let readingIndex {
            words = readingIndex.wordsRemaining(savedLocator: book.locator, progression: progress)
        } else if let pages = book.pageCount ?? pdfPageCount, pages > 0 {
            words = Double(pages) * Double(BookPageCounter.wordsPerPage) * (1 - progress)
        } else {
            return isIndexing ? "Calculating time…" : "Time unavailable"
        }
        return "\(ReadingTime.duration(words: words, wordsPerMinute: readingSpeed)) left"
    }

    var body: some View {
        content(timeLeft)
            .task {
                guard book.progression < 1, readingIndex == nil, pdfPageCount == nil else { return }
                isIndexing = true
                defer { isIndexing = false }
                if book.format == .pdf {
                    if book.pageCount == nil { pdfPageCount = PDFDocument(url: fileURL)?.pageCount }
                    return
                }
                readingIndex = try? await EPUBReadingIndex.load(from: fileURL)
            }
    }
}

private enum BookCardFooter {
    case notStarted
    case reading(timeLeft: String)
    case rating(status: ReadingStatus)
}

private struct BookCell: View {
    let book: Book
    let coverURL: URL?
    var cardFooter: BookCardFooter?
    var showsProgressRating = false
    var showsMenu = false
    /// Set while selecting books: whether this one is selected.
    var selected: Bool?

    private let cardRowSpacing: CGFloat = 3
    private let notStartedLabel = "Not started"
    private var progress: Double { min(1, max(0, book.progression)) }

    private var progressPercentage: String {
        BookCardProgress.percentage(progress)
    }

    private var bookAccessibilityLabel: String {
        let name = book.author.isEmpty ? book.title : "\(book.title), by \(book.author)"
        let rating = book.personalRatingQuarterStars.map { "\(personalRatingNumber($0)) out of 5 stars" }
            ?? (cardFooter == nil ? nil : book.communityRating.map {
                "Community rating \($0.average.formatted(.number.precision(.fractionLength(1)))) out of 5, \($0.count.formatted()) \($0.count == 1 ? "rating" : "ratings")"
            })
        let progressLabel = "\(progressPercentage) read"
        let details: [String?]
        switch cardFooter {
        case nil:
            details = [rating ?? "Unrated", progressLabel]
        case .notStarted:
            details = [showsProgressRating ? rating : nil, notStartedLabel]
        case .reading(let timeLeft):
            details = [showsProgressRating ? rating : nil, timeLeft, progressLabel]
        case .rating(let status):
            details = [status.label, rating]
        }
        return ([name] + details.compactMap { $0 }).joined(separator: ", ")
    }

    var body: some View {
        Group {
            if let cardFooter {
                cardContent(footer: cardFooter)
            } else {
                gridContent
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(bookAccessibilityLabel)
        .accessibilityAddTraits(selected == true ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("book-\(book.title)")
    }

    private func cardContent(footer: BookCardFooter) -> some View {
        let coverWidth: CGFloat = 80
        return HStack(alignment: .bottom, spacing: 12) {
            cover.frame(width: coverWidth, height: coverWidth * 1.5)
            BookCardDetailsLayout(minimumHeight: coverWidth * 1.5) {
                cardTitle
                    .frame(maxWidth: .infinity, alignment: .leading)
                cardFooterContent(footer)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
    }

    @ViewBuilder private func cardFooterContent(_ footer: BookCardFooter) -> some View {
        cardFooterRow(footer)
    }

    @ViewBuilder private func cardFooterRow(_ footer: BookCardFooter) -> some View {
        switch footer {
        case .notStarted:
            VStack(alignment: .leading, spacing: cardRowSpacing) {
                if showsProgressRating && book.personalRatingQuarterStars != nil { ratingStars }
                if showsProgressRating && book.personalRatingQuarterStars == nil { communityRatingLine }
                Text(notStartedLabel)
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            }
        case .reading(let timeLeft):
            progressFooter(BookCardProgress(progression: progress, caption: timeLeft))
        case .rating(let status):
            HStack(spacing: 8) {
                let isRated = book.personalRatingQuarterStars != nil
                if isRated { ratingStars }
                if !isRated || status == .dnf {
                    Text(status.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppPalette.secondaryText)
                }
                if !isRated { communityRatingLine }
            }
        }
    }

    private func progressFooter(_ progress: BookCardProgress) -> some View {
        VStack(alignment: .leading, spacing: cardRowSpacing) {
            if showsProgressRating && book.personalRatingQuarterStars != nil { ratingStars }
            if showsProgressRating && book.personalRatingQuarterStars == nil { communityRatingLine }
            progress
        }
    }

    private var cardTitle: some View {
        VStack(alignment: .leading, spacing: cardRowSpacing) {
            bookTitle
            bookAuthor
        }
        .padding(.trailing, showsMenu ? 32 : 0)
    }

    private var gridContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            cover
            HStack(spacing: 6) {
                ratingStars
                Spacer(minLength: 0)
                progressBadge
            }
        }
    }

    private var cover: some View {
        BookCoverView(book: book, coverURL: coverURL, showsPlaceholderTitle: false)
            .overlay(alignment: .topTrailing) {
                if let selected {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? AppPalette.onAccent : .white, AppPalette.accent)
                        .background(Circle().fill(selected ? .clear : .black.opacity(0.35)))
                        .padding(6)
                }
            }
    }

    private var bookTitle: some View {
        Text(book.title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
    }

    @ViewBuilder private var bookAuthor: some View {
        if !book.author.isEmpty {
            Text(book.author)
                .font(.caption)
                .foregroundStyle(AppPalette.secondaryText)
                .lineLimit(1)
        }
    }

    private var ratingStars: some View {
        PersonalRatingStars(quarterStars: book.personalRatingQuarterStars ?? 0)
            .font(.system(size: 13))
    }

    /// Public average in the personal-stars slot while the book is unrated.
    /// One muted glyph + count, so it never reads as the user's own rating.
    @ViewBuilder
    private var communityRatingLine: some View {
        if let rating = book.communityRating {
            let average = rating.average.formatted(.number.precision(.fractionLength(1)))
            let count = rating.count.formatted(.number.notation(.compactName))
            Text("\(Image(systemName: "star.fill")) \(average) (\(count))")
                .font(.caption)
                .foregroundStyle(AppPalette.secondaryText)
        }
    }

    private var progressBadge: some View {
        let diameter: CGFloat = 38
        return Circle()
            .fill(AppPalette.secondarySurface)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(AppPalette.accent.opacity(0.32))
                    .frame(height: diameter * progress)
            }
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(AppPalette.accent.opacity(0.55)))
            .overlay {
                Text(progressPercentage)
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(AppPalette.text)
            }
            .frame(width: diameter, height: diameter)
    }
}

private struct BookCardProgress: View {
    let progression: Double
    let caption: String
    var showsPercentage = true

    static func percentage(_ progression: Double) -> String {
        min(1, max(0, progression)).formatted(.percent.precision(.fractionLength(0)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: min(1, max(0, progression))).tint(AppPalette.accent)
            HStack(spacing: 6) {
                Text(caption)
                if showsPercentage {
                    Spacer(minLength: 0)
                    Text(Self.percentage(progression)).monospacedDigit()
                }
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(AppPalette.secondaryText)
        }
    }
}

private struct HomeReadingDates: View {
    let book: Book
    let database: AppDatabase
    @State private var readingSeconds: Double = 0

    private var timeRead: String {
        let minutes = Int(readingSeconds / 60)
        if minutes == 0 { return readingSeconds > 0 ? "<1 min" : "0 min" }
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    private var startedDate: String {
        book.startedReadingAt?.usDateString ?? "Unknown"
    }

    private var lastReadDate: String {
        guard let date = book.lastOpenedAt else { return "Unknown" }
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.usDateString
    }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            HStack(alignment: .top, spacing: 0) {
                dateColumn("Started", value: startedDate)
                dividedColumn("Last read", value: lastReadDate)
                dividedColumn("Total read", value: timeRead)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: book.id) {
            readingSeconds = 0
            do {
                for try await seconds in database.observeTotalReadingTime(id: book.id) {
                    readingSeconds = seconds
                }
            } catch { }
        }
    }

    private func dividedColumn(_ label: String, value: String) -> some View {
        dateColumn(label, value: value)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(AppPalette.border)
                    .frame(width: 1)
                    .accessibilityHidden(true)
            }
    }

    private func dateColumn(_ label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .foregroundStyle(AppPalette.secondaryText)
            Text(value)
                .fontWeight(.semibold)
                .foregroundStyle(AppPalette.text)
        }
        .font(.caption2)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity)
    }
}

private struct BookCardDetailsLayout: Layout {
    let minimumHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let contentProposal = ProposedViewSize(width: width, height: nil)
        let contentHeight = subviews[0].sizeThatFits(contentProposal).height
            + subviews[1].sizeThatFits(contentProposal).height
        return CGSize(width: width, height: max(minimumHeight, contentHeight + 6))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let contentProposal = ProposedViewSize(width: bounds.width, height: nil)
        subviews[0].place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top, proposal: contentProposal)
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom, proposal: contentProposal)
    }
}

struct DuplicateImportReview: View {
    let suggestion: DuplicateImportSuggestion
    let coverURL: URL?
    let onResolve: (Bool) async throws -> Void
    @State private var resolving = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 20) {
            BookCoverView(book: suggestion.existingBook, coverURL: coverURL, showsPlaceholderTitle: false)
                .frame(width: 72)
            Text("Already in Your Books")
                .font(.system(.title3, design: .serif).weight(.semibold))
                .multilineTextAlignment(.center)
            if let error {
                Text(error).font(.footnote).foregroundStyle(AppPalette.error)
            }
            HStack(spacing: 12) {
                Button { resolve(merge: false) } label: {
                    Text("Keep Separate")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .foregroundStyle(AppPalette.text)
                        .background(AppPalette.heatmapColors[1], in: Capsule())
                }
                .buttonStyle(.plain)
                Button { resolve(merge: true) } label: {
                    Text("Merge")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .foregroundStyle(AppPalette.onAccent)
                        .background(AppPalette.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(24)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(AppPalette.background)
                .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
        }
        .foregroundStyle(AppPalette.text)
        .disabled(resolving)
        .overlay { if resolving { ProgressView() } }
    }

    private func resolve(merge: Bool) {
        resolving = true
        error = nil
        Task { @MainActor in
            defer { resolving = false }
            do { try await onResolve(merge) }
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct PresentationBackgroundModifier: ViewModifier {
    let color: Color
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(color)
        } else {
            content.background(color)
        }
    }
}

private struct EmptyLibraryView: View {
    let onAdd: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical")
                .font(.system(size: 52))
                .foregroundStyle(AppPalette.secondaryText)
            Text("Your library is empty")
                .font(.system(.title2, design: .serif).weight(.semibold))
            Text("Add EPUB or PDF books from Files, or open one from another app with “Open in Reading Tracker”.")
                .font(.subheadline)
                .foregroundStyle(AppPalette.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button(action: onAdd) {
                Label("Add Books", systemImage: "plus")
                    .padding(.horizontal, 8)
            }
            .buttonStyle(AppPrimaryButtonStyle())
            .padding(.top, 6)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
