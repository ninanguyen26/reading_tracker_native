import struct ReadiumShared.Locator
import SwiftUI

struct BookDetailsScreen: View {
    @State private var book: Book
    let coverURL: URL?
    let fromReader: Bool
    let libraryBooks: [Book]
    let onRead: () -> Void
    let onDeleted: () -> Void
    let onOpenBook: (String) -> Void
    let onOpenAuthor: (String) -> Void
    let onOpenGenre: (BookGenre) -> Void
    let onOpenTag: (String) -> Void
    let onOpenLocation: (Locator) -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @State private var showingLookup = false
    @State private var showingGenres = false
    @State private var showingTags = false
    @State private var showingShelves = false
    @State private var shelfNames: [String] = []
    @State private var confirmingDelete = false
    @State private var deletingBook = false
    @State private var deleteError: String?
    @State private var expandedTitle = false
    @State private var collapsedTitleHeight: CGFloat = 0
    @State private var fullTitleHeight: CGFloat = 0
    @State private var expandedDescription = false
    @State private var loadingPages = true
    @State private var showingContentWarnings = false
    @State private var showingSources = false
    @State private var readingStatusError: String?
    @State private var savedLocationUnavailable = false
    @State private var finishedBook: Book?
    @State private var bookToReview: Book?
    @State private var section: Section = .about
    private var description: String? { BookDetailsText.description(book.description) }

    private enum Section {
        case about, myReading, quotes
    }

    init(book: Book, coverURL: URL?, fromReader: Bool, libraryBooks: [Book],
         onRead: @escaping () -> Void, onDeleted: @escaping () -> Void, onOpenBook: @escaping (String) -> Void,
         onOpenAuthor: @escaping (String) -> Void, onOpenGenre: @escaping (BookGenre) -> Void,
         onOpenTag: @escaping (String) -> Void, onOpenLocation: @escaping (Locator) -> Void) {
        _book = State(initialValue: book)
        self.coverURL = coverURL
        self.fromReader = fromReader
        self.libraryBooks = libraryBooks
        self.onRead = onRead
        self.onDeleted = onDeleted
        self.onOpenBook = onOpenBook
        self.onOpenAuthor = onOpenAuthor
        self.onOpenGenre = onOpenGenre
        self.onOpenTag = onOpenTag
        self.onOpenLocation = onOpenLocation
    }
    private var languages: [String] { BookDetailsText.nonempty(book.languages) }
    private var metadataSources: [String: String] {
        var sources = book.openLibraryFields.filter {
            ($0.key != "description" || description != nil) && $0.key != "subjects" &&
            (OpenLibraryClient.validKey($0.value, kind: "books", suffix: "M") ||
             OpenLibraryClient.validKey($0.value, kind: "works", suffix: "W"))
        }
        if book.pageCountSource == .openLibrary, let key = book.pageCountEditionKey,
           OpenLibraryClient.validKey(key, kind: "books", suffix: "M") { sources["pages"] = key }
        for (field, url) in book.hardcoverFields where
            (field != "description" || description != nil) && Self.validHardcoverURL(url) {
            sources[field] = url
        }
        if book.pageCountSource == .hardcover, let url = book.pageCountEditionKey,
           Self.validHardcoverURL(url) { sources["pages"] = url }
        if let publicationYear = book.publicationYear, let url = publicationYear.sourceURL,
           Self.validHardcoverURL(url) { sources[publicationYear.label] = url }
        for (field, url) in book.googleBooksFields where
            (field != "description" || description != nil) && url.hasPrefix("https://books.google.com") {
            sources[field] = url
        }
        if book.pageCountSource == .googleBooks, sources["pages"] == nil {
            sources["pages"] = "https://books.google.com"
        }
        return sources
    }

    /// One row per source, however many record URLs its fields point at
    /// (Hardcover book vs edition, Open Library work vs edition).
    private var sourceGroups: [(name: String, url: URL, fields: String)] {
        var fieldsBySource: [String: [String]] = [:]
        var linkBySource: [String: String] = [:]
        for (field, value) in metadataSources {
            let name: String
            let link: String
            if value.hasPrefix("https://hardcover.app/") {
                name = "Hardcover"
                link = value.replacingOccurrences(of: #"/editions/[0-9]+$"#, with: "",
                                                   options: .regularExpression)
            } else if value.hasPrefix("https://books.google.com") {
                name = "Google Books"
                link = value
            } else {
                name = "Open Library"
                link = "https://openlibrary.org\(value)"
            }
            fieldsBySource[name, default: []].append(field)
            // Prefer the most specific record: an edition over a work, a volume over the homepage.
            if let existing = linkBySource[name] {
                if existing.contains("/works/") && link.contains("/books/") { linkBySource[name] = link }
                if existing == "https://books.google.com" && link != existing { linkBySource[name] = link }
            } else {
                linkBySource[name] = link
            }
        }
        return ["Open Library", "Hardcover", "Google Books"].compactMap { name in
            guard let fields = fieldsBySource[name], let link = linkBySource[name],
                  let url = URL(string: link) else { return nil }
            let labels = Set(fields.map { field in
                switch field {
                case "contentWarnings": "Content Warnings"
                case "pages": "Pages"
                default: OpenLibraryField(rawValue: field)?.label ?? field.capitalized
                }
            }).sorted()
            return (name: name, url: url, fields: labels.joined(separator: ", "))
        }
    }
    private static func validHardcoverURL(_ value: String) -> Bool {
        value.range(of: #"^https://hardcover\.app/books/[0-9]+(?:/editions/[0-9]+)?$"#,
                    options: .regularExpression) != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                bookHeader
                readingActions
                if showsReadingProgress {
                    progressRow
                }
                sectionTabs

                switch section {
                case .about:
                    about
                case .myReading:
                    BookReadingActivity(book: $book)
                    overallMoodsCard
                    thoughtsCard
                    ReactionHistory(bookID: book.id) { reaction in
                        openSavedLocation(try? Locator(jsonString: reaction.locator))
                    }
                case .quotes:
                    BookQuotes(bookID: book.id) { highlight in
                        openSavedLocation(highlight.readerLocator)
                    }
                }
            }
            .frame(maxWidth: 600)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { readFooter }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .toolbarBackground(AppPalette.background, for: .navigationBar)
        .navigationTitle("Book Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { bookActions }
        }
        .disabled(deletingBook)
        .sheet(isPresented: $showingLookup) { OpenLibraryLookupScreen(book: book, coverURL: coverURL) { book = $0 }.presentationDetents([.large]) }
        .sheet(isPresented: $showingGenres) { BookGenreEditor(book: book) { book = $0 } }
        .sheet(isPresented: $showingTags) { TagsEditor(book: book, libraryTags: allLibraryTags) { book = $0 }.presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showingShelves) { ManageBookShelvesSheet(bookID: book.id) }
        .personalReview(finishedBook: $finishedBook, bookToReview: $bookToReview)
        .alert("Couldn’t open this spot", isPresented: $savedLocationUnavailable) {
            Button("OK", role: .cancel) {}
        }
        .alert("Delete “\(book.title)”?", isPresented: $confirmingDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Book", role: .destructive, action: deleteBook)
        } message: {
            Text("This removes the book and its reading progress, bookmarks, highlights, rating, thoughts, reactions, and journal entries from this device.")
        }
        .alert("Couldn’t delete book", isPresented: Binding(
            get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .alert("Couldn’t update reading status", isPresented: Binding(
            get: { readingStatusError != nil },
            set: { if !$0 { readingStatusError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(readingStatusError ?? "")
        }
        .task {
            do {
                for try await books in environment.database.observeBooks() {
                    if let saved = books.first(where: { $0.id == book.id }) { book = saved }
                }
            } catch { /* Keep already loaded details if observation ends. */ }
        }
        .task(id: book.id) {
            let bookID = book.id
            do {
                for try await shelfList in environment.database.observeShelves() {
                    shelfNames = shelfList.shelves.filter { shelfList.isBook(bookID, on: $0.id) }.map(\.name)
                }
            } catch { /* Keep the last known shelf names if observation ends. */ }
        }
        .task(id: book.id + "|" + (book.openLibraryEditionKey ?? "")) {
            await environment.importer.updatePageCount(for: book)
            loadingPages = false
        }
        .task(id: book.id) {
            await environment.importer.updatePublicationYears(id: book.id)
        }
        .task(id: book.id) {
            guard book.description != nil, description == nil,
                  let key = book.openLibraryWorkKey,
                  OpenLibraryClient.validKey(key, kind: "works", suffix: "W"),
                  let work = try? await OpenLibraryClient.shared.work(key) else { return }
            _ = try? await environment.database.enrichBook(
                id: book.id, metadata: OpenLibraryMetadata(work: work, edition: nil), fields: [.description]
            )
        }
    }

    private var bookActions: some View {
        Menu {
            Button(role: .destructive) { confirmingDelete = true } label: {
                Label("Delete Book", systemImage: "trash")
            }
        } label: {
            Label("Book Actions", systemImage: "ellipsis")
        }
        .disabled(deletingBook)
    }

    private func deleteBook() {
        guard !deletingBook else { return }
        deletingBook = true
        let book = book
        Task {
            do {
                try await environment.importer.delete(book)
                onDeleted()
            } catch {
                deletingBook = false
                deleteError = error.localizedDescription
            }
        }
    }

    private var readFooter: some View {
        Button(action: onRead) {
            Label(fromReader || book.progression > 0 ? "Continue Reading" : "Read Book", systemImage: "book")
                .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(AppPrimaryButtonStyle())
        .frame(maxWidth: 600)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(AppPalette.surface, ignoresSafeAreaEdges: .bottom)
        .overlay(alignment: .top) { Divider().overlay(AppPalette.border) }
    }

    private var sectionTabs: some View {
        HStack(alignment: .bottom, spacing: 0) {
            sectionTab("About", for: .about)
            sectionTab("My Reading", for: .myReading)
            sectionTab("Quotes", for: .quotes)
        }
        .background(alignment: .bottom) {
            Divider().overlay(AppPalette.border)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Book Details Section")
    }

    private func sectionTab(_ title: String, for tab: Section) -> some View {
        let isSelected = section == tab
        return Button { section = tab } label: {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? AppPalette.accent : AppPalette.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.bottom, 5)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .bottom)
                .overlay(alignment: .bottom) {
                    if isSelected {
                        Capsule().fill(AppPalette.accent).frame(height: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var about: some View {
        if let description { synopsisCard(description) }
        genresCard
        let moods = BookDetailsText.hardcoverMoods(book.hardcoverMoods ?? [])
        if !moods.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                heading("Moods")
                readingTagChips(moods, lowercase: true)
            }
            .detailsCard()
        }
        tagsCard
        if let warnings = book.hardcoverContentWarnings, !warnings.isEmpty {
            contentWarningsCard(warnings)
        }
        metadataCard
        BookDiscoverySection(book: book, coverURL: coverURL, libraryBooks: libraryBooks, onOpenBook: onOpenBook)
        if let missingSubtitle = book.missingLookupDetailsSubtitle {
            Button { showingLookup = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Find Missing Details")
                        Text(missingSubtitle)
                            .font(.caption)
                            .foregroundStyle(AppPalette.secondaryText)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppPalette.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 12)
            }
            .buttonStyle(DetailsActionStyle())
            .accessibilityLabel("Find Missing Details, missing: \(missingSubtitle)")
            .accessibilityIdentifier("find-missing-details")
        }
        if !metadataSources.isEmpty { sourcesCard }
    }

    private var readingActions: some View {
        HStack(spacing: 12) {
            readingStatusControl
            shelvesControl
        }
    }

    private var shelvesControl: some View {
        let title = shelfNames.first ?? "Shelves"
        let remainingCount = shelfNames.count - 1
        return Button { showingShelves = true } label: {
            HStack(spacing: 6) {
                Label(title, systemImage: "books.vertical")
                    .lineLimit(1)
                if remainingCount > 0 {
                    Text("+\(remainingCount)")
                        .font(.caption.monospacedDigit())
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(DetailsActionStyle())
        .accessibilityLabel("Shelves")
        .accessibilityValue(shelfNames.formatted(.list(type: .and)))
    }

    private var readingStatusControl: some View {
        Menu {
            ReadingStatusOptions(current: book.readingStatus) { status in
                let id = book.id
                Task {
                    do {
                        if let saved = try await environment.database.setReadingStatus(status, for: [id]) {
                            finishedBook = saved
                        }
                    } catch {
                        readingStatusError = error.localizedDescription
                    }
                }
            }
        } label: {
            Label(book.readingStatus.label, systemImage: "chevron.up.chevron.down")
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(DetailsActionStyle())
        .accessibilityLabel("Reading Status")
        .accessibilityValue(book.readingStatus.label)
        .accessibilityIdentifier("book-reading-status")
    }

    private var showsReadingProgress: Bool {
        switch book.readingStatus {
        case .reading: true
        case .finished: false
        case .tbr, .dnf: book.progression > 0
        }
    }

    private var progressRow: some View {
        HStack(spacing: 10) {
            ProgressView(value: book.progression)
                .tint(AppPalette.accent)
                .frame(maxWidth: .infinity)
            Text(book.progression.formatted(.percent.precision(.fractionLength(0))))
                .font(.caption.monospacedDigit())
                .fixedSize(horizontal: true, vertical: false)
        }
        .foregroundStyle(AppPalette.secondaryText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading progress")
        .accessibilityValue(book.progression.formatted(.percent.precision(.fractionLength(0))))
    }

    private var bookHeader: some View {
        HStack(alignment: .top, spacing: 18) {
            BookCoverView(book: book, coverURL: coverURL)
                .frame(width: 124)
            VStack(alignment: .leading, spacing: 8) {
                bookTitle
                if !book.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   book.author != "Unknown author" {
                    Button { onOpenAuthor(book.author) } label: {
                        Text(book.author)
                            .font(.subheadline)
                            .foregroundStyle(AppPalette.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("View books by \(book.author)")
                }
                personalRatingControl
                communityRatingLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    private var bookTitle: some View {
        HStack(alignment: .top, spacing: 0) {
            titleText(lineLimit: expandedTitle ? nil : 2)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)

            if collapsedTitleHeight > 0 && fullTitleHeight > collapsedTitleHeight {
                Button { expandedTitle.toggle() } label: {
                    Image(systemName: expandedTitle ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppPalette.secondaryText)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expandedTitle ? "Collapse title" : "Show full title")
            }
        }
        .background {
            // Measure before reserving space for the chevron so its visibility stays stable.
            ZStack {
                titleText(lineLimit: 2)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        collapsedTitleHeight = $0
                    }
                titleText(lineLimit: nil)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        fullTitleHeight = $0
                    }
            }
            .hidden()
        }
    }

    private func titleText(lineLimit: Int?) -> some View {
        Text(book.title)
            .font(.system(.title3, design: .serif).weight(.semibold))
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var personalRatingControl: some View {
        Button { bookToReview = book } label: {
            PersonalRatingStars(quarterStars: book.personalRatingQuarterStars ?? 0)
                .font(.subheadline)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Your Rating")
        .accessibilityValue(book.personalRatingQuarterStars.map { "\(personalRatingNumber($0)) out of 5" } ?? "Not rated")
        .accessibilityIdentifier("personal-rating")
    }

    /// Community average as one muted line under the personal stars:
    /// count-weighted across Hardcover, Open Library, and Google Books.
    /// Single star glyph + count, so it never reads as a second rating
    /// control. Always shown when any source has a rating, rated or not.
    @ViewBuilder
    private var communityRatingLine: some View {
        if let rating = book.communityRating {
            let average = rating.average.formatted(.number.precision(.fractionLength(1)))
            let countLabel = rating.count.formatted(.number.notation(.compactName))
            Text("\(Image(systemName: "star.fill")) \(average) · \(countLabel) \(rating.count == 1 ? "rating" : "ratings")")
                .font(.footnote)
                .foregroundStyle(AppPalette.secondaryText)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Community rating, \(average) out of 5, \(rating.count.formatted()) \(rating.count == 1 ? "rating" : "ratings")")
                .accessibilityIdentifier("community-rating")
        }
    }

    private var thoughtsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                heading("Thoughts")
                Spacer(minLength: 0)
                Button { bookToReview = book } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(DetailsHeaderActionStyle())
                .accessibilityLabel("Edit Thoughts")
            }
            if let thoughts = book.personalThoughts, !thoughts.isEmpty {
                Text(verbatim: thoughts)
                    .font(.subheadline)
                    .textSelection(.enabled)
            } else {
                Text("No thoughts yet.")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.secondaryText)
            }
        }
        .detailsCard()
    }

    private var overallMoodsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                heading("Overall Moods")
                Spacer(minLength: 0)
                Button { bookToReview = book } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(DetailsHeaderActionStyle())
                .accessibilityLabel("Edit Overall Moods")
            }
            if let moods = book.personalMoods, !moods.isEmpty {
                readingTagChips(moods.map(\.rawValue))
            } else {
                Text("No moods selected.")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.secondaryText)
            }
        }
        .detailsCard()
    }

    private func synopsisCard(_ description: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Description")
            Text(synopsisText(description))
                .font(.subheadline)
                .lineSpacing(4)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("details-description")
                .environment(\.openURL, OpenURLAction { url in
                    guard url.scheme == "book-description" else { return .systemAction }
                    withAnimation(.easeInOut(duration: 0.2)) { expandedDescription.toggle() }
                    return .handled
                })
        }
        .detailsCard()
    }

    private var pageCountLabel: String {
        guard let count = book.pageCount, count > 0 else { return loadingPages ? "Calculating…" : "Unavailable" }
        return count.formatted() + (book.pageCountSource == .estimated ? " (estimated)" : "")
    }

    private func synopsisText(_ description: String) -> AttributedString {
        guard description.count > 280 else { return AttributedString(description) }
        var excerpt = String(description.prefix(220)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let boundary = excerpt.lastIndex(where: \.isWhitespace), excerpt[..<boundary].count > 140 {
            excerpt = String(excerpt[..<boundary])
        }
        var text = AttributedString(expandedDescription ? description + " " : excerpt + "… ")
        var action = AttributedString(expandedDescription ? "Show Less" : "Read More")
        action.link = URL(string: "book-description://toggle")!
        action.foregroundColor = AppPalette.accent
        action.underlineStyle = .single
        action.inlinePresentationIntent = .stronglyEmphasized
        text.append(action)
        return text
    }

    private var genresCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                heading("Genres")
                Spacer(minLength: 0)
                Button { showingGenres = true } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(DetailsHeaderActionStyle())
                .accessibilityLabel("Edit Genres")
            }
            DetailsFlowLayout(spacing: 8) {
                if book.genres.isEmpty {
                    detailChip("Unclassified")
                }
                ForEach(book.genres) { genre in
                    Button { onOpenGenre(genre) } label: {
                        detailChip(genre.displayName, interactive: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .detailsCard()
    }

    private var allLibraryTags: [String] {
        Array(Set(libraryBooks.flatMap(\.tags))).sorted()
    }

    private var tagsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                heading("Tags")
                Spacer(minLength: 0)
                Button { showingTags = true } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(DetailsHeaderActionStyle())
                .accessibilityLabel("Edit Tags")
            }
            if book.tags.isEmpty {
                Text("No tags yet")
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
            } else {
                readingTagChips(book.tags, tappable: true)
            }
        }
        .detailsCard()
    }

    private var metadataCard: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 16, alignment: .topLeading),
                            GridItem(.flexible(), spacing: 16, alignment: .topLeading)],
                  alignment: .leading, spacing: 16) {
            if book.format != .none {
                metadataCell("Format", value: book.format.label)
            }
            if let publisher = book.publisher, !publisher.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                metadataCell("Publisher", value: publisher)
            }
            if let publicationYear = book.publicationYear {
                metadataCell(publicationYear.label, value: String(publicationYear.year))
            }
            metadataCell("Pages", value: pageCountLabel)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("details-pages")
            if !languages.isEmpty {
                metadataCell(languages.count == 1 ? "Language" : "Languages",
                             value: languages.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 }.joined(separator: ", "))
            }
            if let isbn = book.isbn {
                metadataCell("ISBN", value: isbn)
            }
        }
        .detailsCard()
    }

    private func readingTagChips(_ tags: [String], lowercase: Bool = false, tappable: Bool = false) -> some View {
        DetailsFlowLayout(spacing: 8) {
            ForEach(tags, id: \.self) { tag in
                if tappable {
                    Button { onOpenTag(tag) } label: {
                        detailChip(lowercase ? tag.lowercased() : tag, interactive: true)
                    }
                } else {
                    detailChip(lowercase ? tag.lowercased() : tag)
                }
            }
        }
    }

    private func contentWarningsCard(_ warnings: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation { showingContentWarnings.toggle() }
            } label: {
                HStack {
                    heading("Content Warnings")
                    Spacer()
                    Image(systemName: showingContentWarnings ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppPalette.secondaryText)
                        .accessibilityHidden(true)
                }
                .padding([.top, .horizontal], 16)
                .padding(.bottom, showingContentWarnings ? 10 : 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingContentWarnings ? "Hide content warnings" : "Show content warnings")
            .accessibilityIdentifier("content-warnings-disclosure")

            if showingContentWarnings {
                readingTagChips(warnings)
                    .padding([.horizontal, .bottom], 16)
            }
        }
        .detailsCard(padding: 0)
    }

    private var sourcesCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation { showingSources.toggle() }
            } label: {
                HStack {
                    heading("Metadata Sources")
                    Spacer()
                    Image(systemName: showingSources ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppPalette.secondaryText)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingSources ? "Hide metadata sources" : "Show metadata sources")
            .accessibilityIdentifier("metadata-sources-disclosure")

            if showingSources {
                ForEach(sourceGroups, id: \.name) { group in
                    Divider().padding(.leading, 16)
                    Link(destination: group.url) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppPalette.text)
                                    .multilineTextAlignment(.leading)
                                Text(group.fields)
                                .font(.caption)
                                .foregroundStyle(AppPalette.secondaryText)
                                .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .detailsCard(padding: 0)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold))
            .foregroundStyle(AppPalette.secondaryText)
            .accessibilityAddTraits(.isHeader)
    }

    private func openSavedLocation(_ locator: Locator?) {
        guard let locator else {
            savedLocationUnavailable = true
            return
        }
        onOpenLocation(locator)
    }
}

private struct BookReadingActivity: View {
    @Binding var book: Book
    @EnvironmentObject private var environment: AppEnvironment
    @State private var activity: ReadingActivity?
    @State private var loadFailed = false
    @State private var editingStartDate = false
    @State private var editingFinishDate = false
    @State private var showingSessions = false
    @State private var pendingStartDate: Date = .now
    @State private var pendingFinishDate: Date = .now

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 2)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: columns, spacing: 10) {
                editableDateCard("Start date", date: book.startedReadingAt) {
                    pendingStartDate = book.startedReadingAt ?? .now
                    editingStartDate = true
                }
                editableDateCard("Finish date", date: book.finishedReadingAt) {
                    pendingFinishDate = book.finishedReadingAt ?? .now
                    editingFinishDate = true
                }
                editableMetricCard("Sessions", value: Text(activity?.sessions.formatted() ?? "—")) {
                    showingSessions = true
                }
                metricCard("Avg. session length", value: durationLabel(activity?.averageSessionSeconds))
                metricCard("Reading speed", value: speedLabel(activity?.pagesPerMinute(pageCount: book.pageCount)))
                metricCard("Total time", value: durationLabel(activity?.totalSeconds))
            }
            if loadFailed {
                Text("Couldn’t load reading activity.")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.error)
            }
        }
        .sheet(isPresented: $editingStartDate) {
            DateEditSheet(title: "Start date", date: $pendingStartDate, allowClear: book.startedReadingAt != nil) {
                Task { try? await environment.database.setStartedReadingAt(pendingStartDate, for: book.id) }
            } onClear: {
                Task { try? await environment.database.setStartedReadingAt(nil, for: book.id) }
            }
        }
        .sheet(isPresented: $editingFinishDate) {
            DateEditSheet(title: "Finish date", date: $pendingFinishDate, allowClear: book.finishedReadingAt != nil) {
                Task { try? await environment.database.setFinishedReadingAt(pendingFinishDate, for: book.id) }
            } onClear: {
                Task { try? await environment.database.setFinishedReadingAt(nil, for: book.id) }
            }
        }
        .sheet(isPresented: $showingSessions) {
            ReadingSessionsSheet(book: book) { book = $0 }
        }
        .task(id: book.id) {
            activity = nil
            loadFailed = false
            do {
                for try await update in environment.database.observeReadingActivity(id: book.id) {
                    activity = update
                }
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
    }

    private func editableDateCard(_ title: String, date: Date?, onEdit: @escaping () -> Void) -> some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
                dateLabel(date).font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .topLeading)
            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppPalette.secondaryText)
            }
            .buttonStyle(.plain)
        }
        .detailsCard(padding: 12)
    }

    private func editableMetricCard(_ title: String, value: Text, onEdit: @escaping () -> Void) -> some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
                value.font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .topLeading)
            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(AppPalette.secondaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(title.lowercased())")
        }
        .detailsCard(padding: 12)
    }

    private func metricCard(_ title: String, value: Text) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(AppPalette.secondaryText)
            value.font(.subheadline.weight(.semibold))
        }
        .frame(minHeight: 40, alignment: .topLeading)
        .detailsCard(padding: 12)
    }

    private func dateLabel(_ date: Date?) -> Text {
        guard let date else { return Text("—") }
        return Text(date, format: .dateTime.month(.abbreviated).day().year())
    }

    private func durationLabel(_ seconds: Double?) -> Text {
        guard let seconds else { return Text("—") }
        return Text(Duration.seconds(seconds.rounded()), format: .units(
            allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2
        ))
    }

    private func speedLabel(_ speed: Double?) -> Text {
        guard let speed else { return Text("—") }
        return Text("≈\(speed, format: .number.precision(.fractionLength(1...2))) pages/min")
    }
}

private struct BookQuotes: View {
    let bookID: String
    let onOpen: (Highlight) -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @State private var highlights: [Highlight]?
    @State private var loadFailed = false
    @State private var palette = HighlightPaletteStore.load()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if loadFailed {
                Text("Couldn’t load your highlights.")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.error)
                    .detailsCard()
            } else if let highlights {
                if highlights.isEmpty {
                    Text("No highlights yet. Highlight a passage in the reader to save it here.")
                        .font(.subheadline)
                        .foregroundStyle(AppPalette.secondaryText)
                        .detailsCard()
                }
                ForEach(highlights) { highlight in
                    Button { onOpen(highlight) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: highlight.text)
                                .font(.system(.subheadline, design: .serif))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.leading, 9)
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(Color(uiColor: highlight.color.uiColor(in: palette)))
                                        .frame(width: 3)
                                }
                            if !highlight.note.isEmpty {
                                Text(verbatim: highlight.note)
                                    .font(.caption)
                                    .foregroundStyle(AppPalette.secondaryText)
                                    .padding(.leading, 9)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .detailsCard()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Jumps to this passage in the reader")
                }
            } else {
                ProgressView()
                    .accessibilityLabel("Loading highlights")
                    .frame(maxWidth: .infinity)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .highlightPaletteDidChange)) { _ in
            palette = HighlightPaletteStore.load()
        }
        .task(id: bookID) {
            do {
                for try await saved in environment.database.observeHighlights(bookId: bookID) {
                    highlights = saved
                    loadFailed = false
                }
            } catch {
                if !Task.isCancelled { loadFailed = true }
            }
        }
    }
}

extension View {
    func personalReview(finishedBook: Binding<Book?>, bookToReview: Binding<Book?>) -> some View {
        alert(
            "Book Finished",
            isPresented: Binding(
                get: { finishedBook.wrappedValue != nil },
                set: { if !$0 { finishedBook.wrappedValue = nil } }
            ),
            presenting: finishedBook.wrappedValue
        ) { book in
            let hasReview = book.personalRatingQuarterStars != nil ||
                book.personalThoughts?.isEmpty == false || book.personalMoods?.isEmpty == false
            Button(hasReview ? "Edit Review" : "Write a Review") { bookToReview.wrappedValue = book }
            Button("Not Now", role: .cancel) {}
        } message: { book in
            Text("You finished “\(book.title)”.")
        }
        .sheet(item: bookToReview) { PersonalRatingEditor(book: $0) }
    }
}

private struct PersonalRatingEditor: View {
    let book: Book
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var quarterStars: Int
    @State private var ratingWasEdited = false
    @State private var moods: Set<BookMood>
    @State private var thoughts: String
    @State private var saving = false
    @State private var saveFailed = false

    init(book: Book) {
        self.book = book
        _quarterStars = State(initialValue: book.personalRatingQuarterStars ?? 0)
        _moods = State(initialValue: Set(book.personalMoods ?? []))
        _thoughts = State(initialValue: book.personalThoughts ?? "")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ratingControls
                    moodPicker
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Thoughts")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        TextEditor(text: $thoughts)
                            .frame(minHeight: 160)
                            .padding(8)
                            .scrollContentBackground(.hidden)
                            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppPalette.border))
                            .accessibilityLabel("Thoughts")
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(saving)
            .background(AppPalette.background)
            .foregroundStyle(AppPalette.text)
            .navigationTitle("Your Rating")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .alert("Couldn’t save your review", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private var ratingControls: some View {
        VStack(spacing: 2) {
            ratingTrack
            HStack(spacing: 6) {
                adjustment("minus", label: "Decrease rating by a quarter star", step: -1)
                Text(quarterStars == 0 ? "Not rated" : "\(personalRatingNumber(quarterStars)) / 5")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .frame(minWidth: 76)
                adjustment("plus", label: "Increase rating by a quarter star", step: 1)
                Button("Clear") { updateRating(0) }
                    .font(.subheadline)
                    .foregroundStyle(quarterStars == 0 ? AppPalette.secondaryText : AppPalette.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .disabled(quarterStars == 0)
                    .accessibilityLabel("Clear Rating")
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
    }

    private var moodPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Overall Moods")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            DetailsFlowLayout(spacing: 8) {
                ForEach(BookMood.allCases, id: \.self) { mood in
                    let selected = moods.contains(mood)
                    Button {
                        if selected { moods.remove(mood) } else { moods.insert(mood) }
                    } label: {
                        Text(mood.rawValue)
                            .font(.subheadline)
                            .foregroundStyle(selected ? AppPalette.onAccent : AppPalette.text)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(selected ? AppPalette.accent : AppPalette.secondarySurface,
                                        in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var ratingTrack: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            PersonalRatingStars(quarterStars: quarterStars, starWidth: width / 5)
                .font(.system(size: min(34, width / 6)))
                .frame(width: width, height: geometry.size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { setRating(at: $0.location.x, width: width) }
                        .onEnded { setRating(at: $0.location.x, width: width) }
                )
        }
        .frame(maxWidth: 280)
        .frame(height: 52)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Your Rating")
        .accessibilityValue(quarterStars == 0 ? "Not rated" : "\(personalRatingNumber(quarterStars)) out of 5")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjustRating(by: 1)
            case .decrement: adjustRating(by: -1)
            @unknown default: break
            }
        }
    }

    private func setRating(at location: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        let offset = layoutDirection == .rightToLeft ? width - location : location
        let fraction = min(1, max(0, offset / width))
        updateRating(max(1, Int((fraction * 20).rounded(.up))))
    }

    private func adjustRating(by step: Int) {
        updateRating(min(20, max(0, quarterStars + step)))
    }

    private func updateRating(_ rating: Int) {
        quarterStars = rating
        ratingWasEdited = true
    }

    private func adjustment(_ symbol: String, label: String, step: Int) -> some View {
        let enabled = (0...20).contains(quarterStars + step)
        return Button { adjustRating(by: step) } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppPalette.accent)
                .frame(width: 32, height: 32)
                .background(AppPalette.secondarySurface, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .opacity(enabled ? 1 : 0.4)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func save() {
        guard !saving else { return }
        saving = true
        let rating = quarterStars == 0 ? nil : quarterStars
        let selectedMoods = moods
        let draft = thoughts
        let editedRating = ratingWasEdited
        Task {
            defer { saving = false }
            do {
                try await environment.database.savePersonalReview(quarterStars: rating, moods: selectedMoods,
                                                                  thoughts: draft, for: book.id,
                                                                  ratingWasEdited: editedRating)
                dismiss()
            } catch {
                saveFailed = true
            }
        }
    }
}

struct PersonalRatingStars: View {
    let quarterStars: Int
    var starWidth: CGFloat? = nil

    var body: some View {
        HStack(spacing: starWidth == nil ? 4 : 0) {
            ForEach(0..<5) { star in
                let fill = CGFloat(min(4, max(0, quarterStars - star * 4))) / 4
                Image(systemName: "star")
                    .foregroundStyle(Color.gray)
                    .overlay {
                        GeometryReader { geometry in
                            Image(systemName: "star.fill")
                                .foregroundStyle(AppPalette.accent)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .mask(alignment: .leading) {
                                    Rectangle().frame(width: geometry.size.width * fill)
                                }
                        }
                    }
                    .frame(width: starWidth)
            }
        }
    }
}

func personalRatingNumber(_ quarterStars: Int) -> String {
    (Double(quarterStars) / 4).formatted(.number.precision(.fractionLength(0...2)))
}

/// Label stacked over value, for the two-column metadata grid.
func metadataCell(_ title: String, value: String) -> some View {
    metadataCell(title, value: Text(value))
}

private func metadataCell(_ title: String, value: Text) -> some View {
    VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.caption).foregroundStyle(AppPalette.secondaryText)
        value.font(.subheadline).textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
}

func metadataRow(_ title: String, value: String) -> some View {
    metadataRow(title, value: Text(value))
}

private func metadataRow(_ title: String, value: Text) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
        Text(title).font(.caption).foregroundStyle(AppPalette.secondaryText)
            .frame(width: 120, alignment: .leading)
        value.font(.subheadline).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

func hardcoverRatingRow(_ rating: Double, count: Int) -> some View {
    let average = rating.formatted(.number.precision(.fractionLength(1)))
    let countLabel = "\(count.formatted()) \(count == 1 ? "rating" : "ratings")"
    return metadataRow("Hardcover Rating", value: Text("\(average) \(Image(systemName: "star.fill"))/5 · \(countLabel)"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Hardcover rating, \(average) out of 5, \(countLabel)")
}

func detailChip(_ text: String, interactive: Bool = false) -> some View {
    Text(text)
        .font(.caption)
        .foregroundStyle(interactive ? AppPalette.accent : AppPalette.text)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(AppPalette.secondarySurface, in: RoundedRectangle(cornerRadius: 8))
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: interactive ? 44 : nil)
        .contentShape(Rectangle())
}

struct DetailsHeaderActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.semibold))
            .foregroundStyle(AppPalette.accent)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .padding(.top, 12)
            .frame(minWidth: 44, minHeight: 44, alignment: .topTrailing)
            .contentShape(Rectangle())
            .padding(.top, -12)
    }
}

struct DetailsActionStyle: ButtonStyle {
    var cornerRadius: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppPalette.accent)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(configuration.isPressed ? AppPalette.accent.opacity(0.12) : AppPalette.surface,
                        in: shape)
            .overlay(shape.strokeBorder(AppPalette.accent.opacity(0.45), lineWidth: 1))
            .contentShape(shape)
    }
}

extension View {
    func detailsCard(padding: CGFloat = 16) -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(AppPalette.border.opacity(0.65), lineWidth: 1))
    }
}

/// Content-sized chips wrap naturally, including with larger accessibility text.
struct DetailsFlowLayout: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? 600).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, width: bounds.width)
        for (index, point) in arrangement.positions.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                                  proposal: ProposedViewSize(width: arrangement.widths[index], height: nil))
        }
    }
    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, positions: [CGPoint], widths: [CGFloat]) {
        let width = max(1, width)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var positions: [CGPoint] = []
        var widths: [CGFloat] = []
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let itemWidth = min(ideal.width, width)
            let size = subview.sizeThatFits(ProposedViewSize(width: itemWidth, height: nil))
            if x > 0 && x + itemWidth > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            positions.append(CGPoint(x: x, y: y))
            widths.append(itemWidth)
            x += itemWidth + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return (CGSize(width: width, height: y + rowHeight), positions, widths)
    }
}

enum BookDetailsText {
    static func longerDescription(_ candidate: String?, than current: String?) -> String? {
        guard let candidate = description(candidate), candidate.count > (description(current)?.count ?? 0) else { return nil }
        return candidate
    }

    static func nonempty(_ values: [String]) -> [String] {
        values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static let validMoods: Set<String> = [
        "adventurous", "challenging", "dark", "emotional", "funny", "hopeful", "informative",
        "inspiring", "lighthearted", "mysterious", "reflective", "relaxing", "sad", "tense"
    ]

    static func hardcoverMoods(_ values: [String]) -> [String] {
        let moods = nonempty(values).map {
            $0.replacingOccurrences(of: #"^(?=\[|.*\]$)\[?"([^"]+)"\]?$"#, with: "$1", options: .regularExpression)
        }
        var seen = Set<String>()
        return nonempty(moods).filter { validMoods.contains($0.lowercased()) && seen.insert($0.lowercased()).inserted }
    }

    static func series(_ name: String, position: Double?) -> String {
        guard let position, position.isFinite else { return name }
        return "#\(position.formatted(.number.grouping(.never))) of \(name)"
    }

    static func languageCode(_ value: String?) -> String? {
        guard let value else { return nil }
        let identifier = Locale.canonicalLanguageIdentifier(from: value.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let code = Locale.Language(identifier: identifier).languageCode,
              let normalized = code.identifier(.alpha2) ?? code.identifier(.alpha3),
              !["und", "mul", "zxx"].contains(normalized) else { return nil }
        return normalized
    }

    static func previewSynopsis(_ value: String?) -> String? {
        guard let text = description(value) else { return nil }
        let lines = text.components(separatedBy: .newlines).filter { line in
            catalogExtent.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil
        }
        return usableDescription(lines.joined(separator: "\n"))
    }

    private static let catalogExtent: NSRegularExpression = {
        let extent = #"(?:\d+(?:\s*[-–]\s*\d+)?\s*(?:pages?|pp?\.?|leaves)|\d+(?:[.,]\d+)?\s*(?:cm|mm|inches|in\.?)|ISBN(?:[- ](?:10|13))?\s*:?\s*(?:[0-9][- ]?){9,12}[0-9X])"#
        return try! NSRegularExpression(pattern: #"^\s*\#(extent)(?:\s*[,;:]\s*\#(extent))*[.;]?\s*$"#,
                                        options: .caseInsensitive)
    }()

    /// Descriptions can contain HTML. Strip markup before decoding entities so
    /// remote images, stylesheets, and other embedded resources are never loaded.
    static func description(_ value: String?) -> String? {
        guard let value else { return nil }
        let stripped = value
            .replacingOccurrences(of: "(?is)<(script|style)\\b[^>]*>.*?</\\1\\s*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>|</(?:p|div|li|h[1-6])\\s*>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        // Decode text without the HTML attributed-string importer, which starts
        // WebKit and can re-enter SwiftUI's render loop when a record arrives.
        let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
                        "nbsp": " ", "ndash": "–", "mdash": "—", "lsquo": "‘", "rsquo": "’",
                        "ldquo": "“", "rdquo": "”", "hellip": "…", "copy": "©", "reg": "®"]
        let pattern = try! NSRegularExpression(pattern: "&(#(?:[xX][0-9a-fA-F]+|[0-9]+)|[a-zA-Z]+);")
        var decoded = stripped
        for match in pattern.matches(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)).reversed() {
            guard let tokenRange = Range(match.range(at: 1), in: stripped),
                  let fullRange = Range(match.range, in: decoded) else { continue }
            let token = String(stripped[tokenRange])
            let replacement: String?
            if token.hasPrefix("#x") || token.hasPrefix("#X") {
                replacement = UInt32(token.dropFirst(2), radix: 16).flatMap(UnicodeScalar.init).map(String.init)
            } else if token.hasPrefix("#") {
                replacement = UInt32(token.dropFirst()).flatMap(UnicodeScalar.init).map(String.init)
            } else { replacement = entities[token] }
            if let replacement { decoded.replaceSubrange(fullRange, with: replacement) }
        }
        return usableDescription(decoded)
    }

    private static func usableDescription(_ text: String) -> String? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = cleaned.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard !descriptionPlaceholders.contains(normalized) else { return nil }
        // Linguistic word boundaries also support languages without spaces.
        var words = 0
        cleaned.enumerateSubstrings(in: cleaned.startIndex..<cleaned.endIndex, options: .byWords) { _, _, _, stop in
            words += 1
            if words > 1 { stop = true }
        }
        return words > 1 ? cleaned : nil
    }

    private static let descriptionPlaceholders: Set<String> = [
        "hardcover", "hard cover", "hardback", "hardcover edition", "hardback edition",
        "paperback", "paper back", "paperback edition", "softcover", "soft cover", "softback",
        "mass market paperback", "trade paperback", "kindle edition", "digital edition",
        "ebook", "e book", "electronic book", "audiobook", "audio book", "large print",
        "library binding", "a novel", "unknown", "n a", "not available", "no description",
        "no description available", "description unavailable", "none", "null"
    ]
}

private struct DateEditSheet: View {
    let title: String
    @Binding var date: Date
    let allowClear: Bool
    let onSave: () -> Void
    let onClear: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            DatePicker(title, selection: $date, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            onSave()
                            dismiss()
                        }
                    }
                    if allowClear {
                        ToolbarItem(placement: .bottomBar) {
                            Button("Clear date", role: .destructive) {
                                onClear()
                                dismiss()
                            }
                        }
                    }
                }
        }
        .presentationDetents([.medium])
    }
}
