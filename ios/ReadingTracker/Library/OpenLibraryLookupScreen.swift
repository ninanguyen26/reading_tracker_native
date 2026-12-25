import SwiftUI

extension Book {
    /// Fields the manual lookup can actually fill that this book is missing,
    /// in the order they are named on the Book Details button.
    var missingLookupDetailLabels: [String] {
        var labels: [String] = []
        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAuthor.isEmpty || trimmedAuthor == "Unknown author" { labels.append("Author") }
        if BookDetailsText.description(description) == nil { labels.append("Description") }
        if pageCount == nil { labels.append("Pages") }
        if BookDetailsText.nonempty(languages).isEmpty { labels.append("Language") }
        if (publisher ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { labels.append("Publisher") }
        // Deliberately unclassified (manual or out-of-taxonomy) is not missing.
        if isAutomaticallyUnclassified { labels.append("Genres") }
        if BookDetailsText.nonempty(series.map(\.name)).isEmpty { labels.append("Series") }
        return labels
    }

    /// "Description, pages, and language", or nil when nothing is missing.
    var missingLookupDetailsSubtitle: String? {
        let labels = missingLookupDetailLabels
        return labels.isEmpty ? nil : detailList(labels, capitalizeFirst: true)
    }
}

/// Joins field labels as a sentence list: "Description, pages, and language".
fileprivate func detailList(_ labels: [String], capitalizeFirst: Bool) -> String {
    let parts = labels.enumerated().map { index, label in
        index == 0 && capitalizeFirst ? label : label.lowercased()
    }
    switch parts.count {
    case 0: return ""
    case 1: return parts[0]
    case 2: return "\(parts[0]) and \(parts[1])"
    default: return parts.dropLast().joined(separator: ", ") + ", and " + parts[parts.count - 1]
    }
}

struct OpenLibraryLookupScreen: View {
    let book: Book
    let coverURL: URL?
    let onSave: (Book) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var author: String
    @State private var isbn: String
    @State private var editingSearch = false
    @State private var matches: [OpenLibraryMatch] = []
    @State private var gbVolumes: [GoogleBooksVolume] = []
    @State private var olSearching = false
    @State private var gbSearching = false
    @State private var olSearched = false
    @State private var gbSearched = false
    @State private var olError: String?
    @State private var gbError: String?
    @State private var searchError: String?
    @State private var olTask: Task<Void, Never>?
    @State private var gbTask: Task<Void, Never>?

    init(book: Book, coverURL: URL? = nil, onSave: @escaping (Book) -> Void) {
        self.book = book
        self.coverURL = coverURL
        self.onSave = onSave
        _title = State(initialValue: book.title)
        _author = State(initialValue: book.author)
        _isbn = State(initialValue: book.isbn ?? "")
    }

    private var searching: Bool { olSearching || gbSearching }
    private var searchDisabled: Bool {
        searching ||
            (title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
             OpenLibraryISBN.normalize(isbn) == nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    bookHeader
                    searchCard
                    searchButton
                    if let searchError {
                        Text(searchError)
                            .font(.footnote)
                            .foregroundStyle(AppPalette.error)
                    }
                    if olSearched { openLibraryResults }
                    if gbSearched { googleBooksResults }
                    footer
                }
                .frame(maxWidth: 600)
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(AppPalette.background)
            .foregroundStyle(AppPalette.text)
            .navigationTitle("Find Missing Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .onDisappear { olTask?.cancel(); gbTask?.cancel() }
    }

    private var bookHeader: some View {
        HStack(spacing: 14) {
            BookCoverView(book: book, coverURL: coverURL)
                .frame(width: 72)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title)
                    .font(.system(.headline, design: .serif))
                    .lineLimit(3)
                let trimmedAuthor = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedAuthor.isEmpty && trimmedAuthor != "Unknown author" {
                    Text(book.author)
                        .font(.subheadline)
                        .foregroundStyle(AppPalette.secondaryText)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var searchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                sectionHeader("Search")
                Spacer(minLength: 0)
                Button(editingSearch ? "Done" : "Edit") {
                    withAnimation(.easeInOut(duration: 0.2)) { editingSearch.toggle() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.accent)
                .buttonStyle(.plain)
            }
            if editingSearch {
                searchField("Title", prompt: "Required", text: $title)
                    .accessibilityIdentifier("lookup-title")
                searchField("Author", prompt: "Optional", text: $author)
                searchField("ISBN", prompt: "Optional", text: $isbn)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No title" : title)
                        .font(.body)
                        .lineLimit(2)
                    Text(searchSummary)
                        .font(.caption)
                        .foregroundStyle(AppPalette.secondaryText)
                        .lineLimit(2)
                }
            }
        }
        .lookupCard()
    }

    private var searchSummary: String {
        var parts: [String] = []
        let trimmedAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuthor.isEmpty { parts.append(trimmedAuthor) }
        let trimmedISBN = isbn.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedISBN.isEmpty { parts.append("ISBN \(trimmedISBN)") }
        return parts.isEmpty ? "No author or ISBN" : parts.joined(separator: " · ")
    }

    private func searchField(_ label: String, prompt: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(AppPalette.secondaryText)
            TextField(prompt, text: text)
                .submitLabel(.search)
                .onSubmit(searchBoth)
                .padding(10)
                .background(AppPalette.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(AppPalette.border))
        }
    }

    private var searchButton: some View {
        Button(action: searchBoth) {
            HStack(spacing: 8) {
                if searching { ProgressView().tint(AppPalette.onAccent) }
                Text(searching ? "Searching…" : "Search for Missing Details")
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 24)
        }
        .buttonStyle(AppPrimaryButtonStyle())
        .disabled(searchDisabled)
    }

    private var openLibraryResults: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(matches.isEmpty ? "Open Library" : "Open Library · \(matches.count)")
            VStack(spacing: 0) {
                if olSearching {
                    stateRow("Searching Open Library…")
                } else if let olError {
                    errorRow(olError)
                } else if matches.isEmpty {
                    emptyRow
                } else {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { pair in
                        if pair.offset > 0 { Divider().padding(.leading, 14) }
                        NavigationLink {
                            OpenLibraryEditionScreen(book: book, match: pair.element, onSave: saved)
                        } label: {
                            resultRow(
                                title: pair.element.title,
                                meta: openLibraryMeta(pair.element),
                                detail: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("lookup-match-\(pair.element.key)")
                    }
                }
            }
            .lookupCard(padding: 0)
        }
    }

    private func openLibraryMeta(_ match: OpenLibraryMatch) -> String {
        var parts = BookDetailsText.nonempty(match.author_name ?? [])
        if let year = match.first_publish_year { parts.append("first published \(String(year))") }
        return parts.joined(separator: " · ")
    }

    private var googleBooksResults: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(gbVolumes.isEmpty ? "Google Books" : "Google Books · \(gbVolumes.count)")
            VStack(spacing: 0) {
                if gbSearching {
                    stateRow("Searching Google Books…")
                } else if let gbError {
                    errorRow(gbError)
                } else if gbVolumes.isEmpty {
                    emptyRow
                } else {
                    ForEach(Array(gbVolumes.enumerated()), id: \.element.id) { pair in
                        if pair.offset > 0 { Divider().padding(.leading, 14) }
                        NavigationLink {
                            GoogleBooksVolumeReviewScreen(book: book, volume: pair.element, onSave: saved)
                        } label: {
                            resultRow(
                                title: pair.element.title,
                                meta: googleBooksMeta(pair.element),
                                detail: googleBooksDetail(pair.element)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .lookupCard(padding: 0)
        }
    }

    private func googleBooksMeta(_ volume: GoogleBooksVolume) -> String {
        var parts: [String] = []
        if let date = volume.publishedDate { parts.append(date) }
        if let count = volume.pageCount, count > 0 { parts.append("\(count.formatted()) pages") }
        if let language = volume.language {
            parts.append(Locale.current.localizedString(forIdentifier: language) ?? language)
        }
        return parts.joined(separator: " · ")
    }

    /// Which of this book's missing fields the volume can supply.
    private func googleBooksDetail(_ volume: GoogleBooksVolume) -> String? {
        var labels: [String] = []
        if volume.description != nil && BookDetailsText.description(book.description) == nil {
            labels.append("description")
        }
        if let count = volume.pageCount, count > 0, book.pageCount == nil { labels.append("pages") }
        if volume.language != nil && BookDetailsText.nonempty(book.languages).isEmpty {
            labels.append("language")
        }
        if volume.publisher != nil && (book.publisher ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            labels.append("publisher")
        }
        if !volume.categories.isEmpty && book.isAutomaticallyUnclassified {
            labels.append("genres")
        }
        return labels.isEmpty ? nil : "Has " + detailList(labels, capitalizeFirst: false)
    }

    private func resultRow(title: String, meta: String, detail: String?) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppPalette.text)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(AppPalette.secondaryText)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
                if let detail {
                    Text(detail)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppPalette.accent)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.secondaryText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func stateRow(_ message: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(message)
                .font(.footnote)
                .foregroundStyle(AppPalette.secondaryText)
            Spacer(minLength: 0)
        }
        .padding(14)
    }

    private func errorRow(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(AppPalette.error)
            Button("Retry", action: searchBoth)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.accent)
                .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private var emptyRow: some View {
        Text("No matches. Try changing the title or removing the author or ISBN.")
            .font(.footnote)
            .foregroundStyle(AppPalette.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Text("Search sends the title and author, or ISBN, to Open Library and Google Books. Your book file stays on this device. Existing details and covers are preserved.")
                .font(.caption)
                .foregroundStyle(AppPalette.secondaryText)
                .multilineTextAlignment(.center)
            HStack(spacing: 6) {
                Link("About Open Library", destination: URL(string: "https://openlibrary.org")!)
                Text("·").foregroundStyle(AppPalette.secondaryText)
                Link("About Google Books", destination: URL(string: "https://books.google.com")!)
            }
            .font(.caption)
            .foregroundStyle(AppPalette.accent)
        }
        .frame(maxWidth: .infinity)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption.weight(.semibold))
            .tracking(1)
            .foregroundStyle(AppPalette.secondaryText)
            .accessibilityAddTraits(.isHeader)
    }

    private func saved(_ updated: Book) { onSave(updated); dismiss() }

    private func validSearch() -> Bool {
        if !isbn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            OpenLibraryISBN.normalize(isbn) == nil {
            searchError = "Enter a valid ISBN, or clear it to search by title and author."
            return false
        }
        searchError = nil
        return true
    }

    private func searchBoth() {
        guard validSearch() else { return }
        editingSearch = false
        searchOpenLibrary()
        searchGoogleBooks()
    }

    private func searchOpenLibrary() {
        guard !olSearching else { return }
        olSearching = true
        olSearched = true
        olError = nil
        matches = []
        let title = title, author = author, isbn = isbn
        olTask = Task { @MainActor in
            defer { olSearching = false }
            do {
                matches = try await OpenLibraryClient.shared.search(title: title, author: author, isbn: isbn)
            } catch is CancellationError {} catch { olError = error.localizedDescription }
        }
    }

    private func searchGoogleBooks() {
        guard !gbSearching else { return }
        gbSearching = true
        gbSearched = true
        gbError = nil
        gbVolumes = []
        let title = title, author = author, isbn = isbn
        gbTask = Task { @MainActor in
            defer { gbSearching = false }
            do {
                gbVolumes = try await GoogleBooksClient.shared.search(title: title, author: author, isbn: isbn)
            } catch is CancellationError {} catch { gbError = error.localizedDescription }
        }
    }
}

extension View {
    fileprivate func lookupCard(padding: CGFloat = 16) -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(padding)
            .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(AppPalette.border.opacity(0.65), lineWidth: 1))
    }
}

private struct OpenLibraryEditionScreen: View {
    let book: Book
    let match: OpenLibraryMatch
    let onSave: (Book) -> Void
    @State private var work: OpenLibraryRecord?
    @State private var editions: [OpenLibraryRecord] = []
    @State private var loading = false
    @State private var hasMore = true
    @State private var offset = 0
    @State private var error: String?

    private var bookLanguageCodes: Set<String> {
        Set(book.languages.compactMap { BookDetailsText.languageCode($0) })
    }

    private func matchesBookLanguage(_ edition: OpenLibraryRecord) -> Bool {
        let codes = Set(edition.languages.compactMap { BookDetailsText.languageCode($0) })
        return !codes.isDisjoint(with: bookLanguageCodes)
    }

    private var sortedEditions: [OpenLibraryRecord] {
        editions.sorted { matchesBookLanguage($0) && !matchesBookLanguage($1) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.title)
                        .font(.system(.headline, design: .serif))
                        .lineLimit(3)
                    let authors = BookDetailsText.nonempty(match.author_name ?? [])
                    if !authors.isEmpty {
                        Text(authors.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(AppPalette.secondaryText)
                            .lineLimit(2)
                    }
                }

                if let work {
                    NavigationLink {
                        OpenLibraryReviewScreen(
                            book: book,
                            metadata: OpenLibraryMetadata(work: work, edition: nil, authorNames: match.author_name),
                            onSave: onSave
                        )
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Use general book details")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppPalette.text)
                                    .multilineTextAlignment(.leading)
                                Text("Work-level description, series, and subjects. Choose an edition below to include its language, publisher, and page count.")
                                    .font(.caption)
                                    .foregroundStyle(AppPalette.secondaryText)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .lookupCard()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("EDITIONS")
                            .font(.caption.weight(.semibold))
                            .tracking(1)
                            .foregroundStyle(AppPalette.secondaryText)
                            .accessibilityAddTraits(.isHeader)
                        VStack(spacing: 0) {
                            if sortedEditions.isEmpty && !loading && error == nil {
                                Text("No editions listed for this book.")
                                    .font(.footnote)
                                    .foregroundStyle(AppPalette.secondaryText)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(14)
                            }
                            ForEach(Array(sortedEditions.enumerated()), id: \.element.id) { pair in
                                if pair.offset > 0 { Divider().padding(.leading, 14) }
                                NavigationLink {
                                    OpenLibraryReviewScreen(
                                        book: book,
                                        metadata: OpenLibraryMetadata(work: work, edition: pair.element, authorNames: match.author_name),
                                        onSave: onSave
                                    )
                                } label: {
                                    editionRow(pair.element)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("lookup-edition-\(pair.element.key)")
                            }
                            if loading {
                                if !sortedEditions.isEmpty { Divider().padding(.leading, 14) }
                                HStack(spacing: 10) {
                                    ProgressView()
                                    Text("Loading editions…")
                                        .font(.footnote)
                                        .foregroundStyle(AppPalette.secondaryText)
                                    Spacer(minLength: 0)
                                }
                                .padding(14)
                            }
                        }
                        .lookupCard(padding: 0)

                        if hasMore && !loading && error == nil {
                            Button { Task { await load() } } label: {
                                Text("Load More Editions").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DetailsActionStyle())
                        }
                    }
                } else if loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading details…")
                            .font(.footnote)
                            .foregroundStyle(AppPalette.secondaryText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                }

                if let error {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(AppPalette.error)
                        Button { Task { await load() } } label: {
                            Text("Try Again").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DetailsActionStyle())
                    }
                    .lookupCard()
                }
            }
            .frame(maxWidth: 600)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .navigationTitle("Choose Edition")
        .navigationBarTitleDisplayMode(.inline)
        .task { if work == nil { await load() } }
    }

    private func editionRow(_ edition: OpenLibraryRecord) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(edition.title ?? match.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppPalette.text)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                let meta = editionMeta(edition)
                if !meta.isEmpty {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(AppPalette.secondaryText)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                }
                if matchesBookLanguage(edition) {
                    Text("Matches your language")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppPalette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AppPalette.accent.opacity(0.12), in: Capsule())
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.secondaryText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private func editionMeta(_ edition: OpenLibraryRecord) -> String {
        var parts: [String] = []
        if let publishDate = edition.publishDate { parts.append(publishDate) }
        parts += BookDetailsText.nonempty(edition.publishers)
        if !edition.languages.isEmpty {
            parts.append(edition.languages
                .map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
                .joined(separator: ", "))
        }
        if let pages = edition.numberOfPages, pages > 0 { parts.append("\(pages.formatted()) pages") }
        return parts.joined(separator: " · ")
    }

    @MainActor private func load() async {
        guard !loading else { return }
        loading = true
        error = nil
        defer { loading = false }
        do {
            if work == nil { work = try await OpenLibraryClient.shared.work(match.key) }
            let page = try await OpenLibraryClient.shared.editions(match.key, offset: offset)
            let ids = Set(editions.map(\.key))
            editions += page.filter { !ids.contains($0.key) }
            offset += 20
            hasMore = page.count == 20
        } catch is CancellationError {} catch { self.error = error.localizedDescription }
    }
}

/// Shared review step for both sources: toggle the fields to add, then save
/// from a sticky bar. Only currently-empty fields are ever offered.
private struct LookupReviewScreen<Field: Hashable & Identifiable>: View {
    let fields: [Field]
    let label: (Field) -> String
    let value: (Field) -> String
    let emptyMessage: String
    let sourceTitle: String
    let sourceURL: URL?
    let onSave: (Set<Field>) async throws -> Void
    @State private var selected: Set<Field>
    @State private var expanded: Set<Field> = []
    @State private var saving = false
    @State private var error: String?

    init(fields: [Field], label: @escaping (Field) -> String, value: @escaping (Field) -> String,
         emptyMessage: String, sourceTitle: String, sourceURL: URL?,
         onSave: @escaping (Set<Field>) async throws -> Void) {
        self.fields = fields
        self.label = label
        self.value = value
        self.emptyMessage = emptyMessage
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.onSave = onSave
        _selected = State(initialValue: Set(fields))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if fields.isEmpty {
                    Text(emptyMessage)
                        .font(.subheadline)
                        .foregroundStyle(AppPalette.secondaryText)
                        .lookupCard()
                } else {
                    ForEach(fields) { field in
                        fieldCard(field)
                    }
                    Text("Only selected, currently empty fields will be added. Your existing metadata and cover stay as they are.")
                        .font(.footnote)
                        .foregroundStyle(AppPalette.secondaryText)
                        .padding(.top, 4)
                }
                if let sourceURL {
                    Link(sourceTitle, destination: sourceURL)
                        .font(.caption)
                        .foregroundStyle(AppPalette.accent)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: 600)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !fields.isEmpty { saveBar }
        }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .navigationTitle("Review Details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fieldCard(_ field: Field) -> some View {
        let text = value(field)
        let isExpanded = expanded.contains(field)
        return VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { selected.contains(field) },
                set: { if $0 { selected.insert(field) } else { selected.remove(field) } }
            )) {
                Text(label(field))
                    .font(.subheadline.weight(.semibold))
            }
            .tint(AppPalette.accent)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(AppPalette.secondaryText)
                .lineLimit(isExpanded ? nil : 4)
                .textSelection(.enabled)
            if text.count > 280 {
                Button(isExpanded ? "Show Less" : "Read More") {
                    if isExpanded { expanded.remove(field) } else { expanded.insert(field) }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.accent)
                .buttonStyle(.plain)
            }
        }
        .lookupCard()
    }

    private var saveBar: some View {
        VStack(spacing: 8) {
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(AppPalette.error)
                    .multilineTextAlignment(.center)
            }
            Button(action: save) {
                HStack(spacing: 8) {
                    if saving { ProgressView().tint(AppPalette.onAccent) }
                    Text(saving ? "Saving…" : selected.count == 1 ? "Add 1 Detail" : "Add \(selected.count) Details")
                }
                .frame(maxWidth: .infinity, minHeight: 24)
            }
            .buttonStyle(AppPrimaryButtonStyle())
            .disabled(selected.isEmpty || saving)
        }
        .frame(maxWidth: 600)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(AppPalette.surface, ignoresSafeAreaEdges: .bottom)
        .overlay(alignment: .top) { Divider().overlay(AppPalette.border) }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        error = nil
        let selected = selected
        Task { @MainActor in
            do {
                try await onSave(selected)
            } catch {
                self.error = error.localizedDescription
                saving = false
            }
        }
    }
}

private struct OpenLibraryReviewScreen: View {
    let book: Book
    let metadata: OpenLibraryMetadata
    let onSave: (Book) -> Void
    @EnvironmentObject private var environment: AppEnvironment

    /// Remote key is percent-encoded as a path; nil hides the source link
    /// instead of crashing on a malformed server value.
    private var sourceURL: URL? {
        let key = metadata.editionKey ?? metadata.workKey
        let path = key.hasPrefix("/") ? key : "/" + key
        guard let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "openlibrary.org"
        components.percentEncodedPath = encodedPath
        return components.url
    }

    var body: some View {
        LookupReviewScreen(
            fields: metadata.availableFields(for: book),
            label: \.label,
            value: { metadata.value(for: $0) },
            emptyMessage: "This record has no additional details for the empty fields in your book.",
            sourceTitle: "Open Library record",
            sourceURL: sourceURL
        ) { selected in
            let saved = try await environment.database.enrichBook(id: book.id, metadata: metadata, fields: selected)
            let rating = try? await OpenLibraryClient.shared.rating(workKey: metadata.workKey)
            try? await environment.database.saveOpenLibraryRating(id: book.id, workKey: metadata.workKey,
                                                                   rating: rating ?? nil)
            onSave(try await environment.database.book(id: book.id) ?? saved)
        }
    }
}

private struct GoogleBooksVolumeReviewScreen: View {
    let book: Book
    let volume: GoogleBooksVolume
    let onSave: (Book) -> Void
    @EnvironmentObject private var environment: AppEnvironment

    private var genreDecisionAndTags: (GenreDecision?, [String]) {
        SubjectGenreMapping.classifyGoogleBooks(volume.categories)
    }

    /// Only fields this book is actually missing, matching the Open Library rule.
    private var availableFields: [GoogleBooksApplyField] {
        var fields: [GoogleBooksApplyField] = []
        if volume.description != nil && BookDetailsText.description(book.description) == nil {
            fields.append(.description)
        }
        if let count = volume.pageCount, count > 0, book.pageCount == nil {
            fields.append(.pageCount)
        }
        if volume.language != nil && BookDetailsText.nonempty(book.languages).isEmpty {
            fields.append(.language)
        }
        if volume.publisher != nil && (book.publisher ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fields.append(.publisher)
        }
        let (decision, tags) = genreDecisionAndTags
        let hasGenresOrTags = !(decision?.genres.isEmpty ?? true) || !tags.isEmpty
        let wantsGenresOrTags = book.isAutomaticallyUnclassified || book.tags.isEmpty
        if hasGenresOrTags && wantsGenresOrTags {
            fields.append(.tagsAndGenres)
        }
        return fields
    }

    /// Remote id is percent-encoded as a query value; nil hides the source
    /// link instead of crashing on a malformed server value.
    private var sourceURL: URL? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encodedID = volume.id.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "books.google.com"
        components.path = "/books"
        components.percentEncodedQuery = "id=\(encodedID)"
        return components.url
    }

    var body: some View {
        LookupReviewScreen(
            fields: availableFields,
            label: \.label,
            value: { previewValue(for: $0) },
            emptyMessage: "This volume has no additional details for the empty fields in your book.",
            sourceTitle: "Google Books",
            sourceURL: sourceURL
        ) { selected in
            let (decision, tags) = genreDecisionAndTags
            let saved = try await environment.database.applyGoogleBooksManual(
                id: book.id,
                description: selected.contains(.description) ? volume.description : nil,
                pageCount: selected.contains(.pageCount) ? volume.pageCount : nil,
                language: selected.contains(.language) ? volume.language : nil,
                publisher: selected.contains(.publisher) ? volume.publisher : nil,
                tags: selected.contains(.tagsAndGenres) ? tags : nil,
                genreDecision: selected.contains(.tagsAndGenres) ? decision : nil,
                rating: volume.rating,
                sourceURL: sourceURL?.absoluteString ?? "https://books.google.com/books"
            )
            onSave(saved)
        }
    }

    private func previewValue(for field: GoogleBooksApplyField) -> String {
        switch field {
        case .description:
            return volume.description ?? ""
        case .pageCount:
            return volume.pageCount.map { "\($0.formatted()) pages" } ?? ""
        case .language:
            return volume.language.flatMap { Locale.current.localizedString(forIdentifier: $0) } ?? volume.language ?? ""
        case .publisher:
            return volume.publisher ?? ""
        case .tagsAndGenres:
            let (decision, tags) = genreDecisionAndTags
            var parts: [String] = []
            if let genres = decision?.genres, !genres.isEmpty {
                parts.append("Genres: " + genres.map(\.rawValue).joined(separator: ", "))
            }
            if !tags.isEmpty {
                parts.append("Tags: " + tags.joined(separator: ", "))
            }
            return parts.joined(separator: "\n")
        }
    }
}
