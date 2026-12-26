import SwiftUI

struct LibraryStatsView: View {
    let books: [Book]
    let coverURL: (Book) -> URL?
    let database: AppDatabase

    @Environment(\.calendar) private var calendar
    @State private var period: StatsPeriod = .yearly
    @State private var date = Date()
    @State private var scope: StatsBookScope = .all

    var body: some View {
        let counts = Dictionary(grouping: books, by: \.readingStatus).mapValues(\.count)
        let interval = period.component.flatMap { calendar.dateInterval(of: $0, for: date) }
        let scopedBooks = scope.status.map { status in books.filter { $0.readingStatus == status } } ?? books
        let periodBooks = scopedBooks.filter { scope.includes($0, in: interval) }
        let ratedBooks = ratedBooksInPeriod(scopedBooks)
        let refreshID = "\(scope.id)-\(interval?.start.timeIntervalSince1970 ?? -1)"
        ScrollView {
            VStack(spacing: 28) {
                statsSection("Your Library") {
                    LibraryCountChart(total: books.count, counts: counts)
                }

                VStack(spacing: 16) {
                    HStack(spacing: 12) {
                        statsHeading("Stats")
                        Spacer(minLength: 8)
                        StatsBookScopePicker(scope: $scope)
                    }
                    .padding(.trailing, 16)

                    if scope != .reading {
                        StatsPeriodNavigator(period: $period, date: $date)
                            .accessibilityElement(children: .contain)
                    }

                    ReadingTotalsCards(interval: interval, scope: scope, books: scopedBooks, database: database)
                        .id(refreshID)

                    if scope.showsReadingActivity, period == .monthly,
                       let month = calendar.dateInterval(of: .month, for: date) {
                        if scope == .all {
                            statsSection("Reading Calendar") {
                                MonthlyReadingCalendar(month: month, books: scopedBooks, coverURL: coverURL,
                                                       database: database, status: scope.status)
                                    .id(refreshID)
                            }
                        }

                        statsSection("Reading by Time of Day") {
                            MonthlyReadingTimeOfDay(month: month, database: database, status: scope.status)
                                .id(refreshID)
                        }
                    } else if scope.showsReadingActivity, period == .yearly,
                              let year = calendar.dateInterval(of: .year, for: date) {
                        if scope == .all {
                            statsSection("Reading Heat Map") {
                                YearlyReadingHeatMap(year: year, database: database, status: scope.status)
                                    .id(refreshID)
                            }
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            statsHeading("Reading Time")
                            YearlyReadingTime(year: year, database: database, status: scope.status)
                                .id(refreshID)
                        }
                    }

                    if scope.showsRatings {
                        statsSection(scope.ratingsTitle) {
                            bestBooks(ratedBooks)
                        }
                    }

                    if scope != .tbr && scope != .reading {
                        VStack(alignment: .leading, spacing: 12) {
                            statsHeading("Authors")
                            StatsAuthorsSection(books: periodBooks, scope: scope, period: period,
                                               interval: interval, database: database)
                        }
                    }

                    statsSection("\(scope.booksTitle) by Genre") {
                        StatsGenresChart(books: periodBooks)
                    }

                    statsSection("\(scope.booksTitle) by Mood") {
                        StatsMoodsChart(books: periodBooks)
                    }
                }
            }
            .padding(20)
        }
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .onChange(of: scope) { newScope in
            if newScope == .reading { period = .allTime }
        }
    }

    private func statsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            statsHeading(title)

            content()
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(BookCardSurface())
        }
    }

    private func statsHeading(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .padding(.horizontal, 16)
            .accessibilityAddTraits(.isHeader)
    }

    private struct RatedBook: Identifiable {
        let book: Book
        let quarterStars: Int
        var ratedAt: Date { book.personalRatingUpdatedAt ?? .distantPast }
        var id: String { book.id }
    }

    private func ratedBooksInPeriod(_ candidates: [Book]) -> [RatedBook] {
        let interval = period.component.flatMap { calendar.dateInterval(of: $0, for: date) }
        return candidates.compactMap { book in
            guard let rating = book.personalRatingQuarterStars else { return nil }
            if period != .allTime {
                if scope == .dnf {
                    let eventDate = book.didNotFinishAt ?? book.addedAt
                    guard let interval,
                          eventDate >= interval.start, eventDate < interval.end else { return nil }
                } else {
                    guard let interval, let finishedAt = book.finishedReadingAt,
                          finishedAt >= interval.start, finishedAt < interval.end else { return nil }
                }
            }
            return RatedBook(book: book, quarterStars: rating)
        }
    }

    @ViewBuilder private func bestBooks(_ books: [RatedBook]) -> some View {
        let ranked = books.sorted { first, second in
            if first.quarterStars != second.quarterStars {
                return first.quarterStars > second.quarterStars
            }
            if first.ratedAt != second.ratedAt { return first.ratedAt > second.ratedAt }
            return first.id < second.id
        }
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12), count: 3)

        if ranked.isEmpty {
            Text(period == .allTime ? "No rated books yet." : "No books rated in this period.")
                .font(.subheadline)
                .foregroundStyle(AppPalette.secondaryText)
        } else {
            LazyVGrid(columns: columns, alignment: .leading) {
                ForEach(ranked.prefix(3)) { rated in
                    VStack(spacing: 8) {
                        BookCoverView(book: rated.book, coverURL: coverURL(rated.book))
                        PersonalRatingStars(quarterStars: rated.quarterStars)
                            .font(.system(size: 11))
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(rated.book.title)
                    .accessibilityValue("\(personalRatingNumber(rated.quarterStars)) out of 5 stars")
                }
            }
        }
    }
}

struct AuthorStatItem {
    let label: String
    let author: String
    let value: String
    let bookCount: Int
}

enum AuthorStats {
    static func mostBooks(books: [Book]) -> AuthorStatItem? {
        var counts: [String: Int] = [:]
        for book in books {
            let a = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty else { continue }
            counts[a, default: 0] += 1
        }
        guard let top = counts.max(by: { $0.value < $1.value }) else { return nil }
        return AuthorStatItem(label: "Most books", author: top.key,
                              value: top.value == 1 ? "1 book" : "\(top.value) books",
                              bookCount: top.value)
    }

    fileprivate static func highestRating(books: [Book], period: StatsPeriod) -> AuthorStatItem? {
        ratingItem(books: books, period: period, highest: true)
    }

    fileprivate static func lowestRating(books: [Book], period: StatsPeriod) -> AuthorStatItem? {
        ratingItem(books: books, period: period, highest: false)
    }

    static func mostOwned(books: [Book]) -> AuthorStatItem? {
        var counts: [String: Int] = [:]
        for book in books {
            let a = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty else { continue }
            counts[a, default: 0] += 1
        }
        guard let top = counts.max(by: { $0.value < $1.value }) else { return nil }
        return AuthorStatItem(label: "Most owned", author: top.key,
                              value: top.value == 1 ? "1 book" : "\(top.value) books",
                              bookCount: top.value)
    }

    static func mostPagesRead(books: [Book]) -> AuthorStatItem? {
        var pages: [String: Int] = [:]
        var counts: [String: Int] = [:]
        for book in books where book.readingStatus == .finished || book.readingStatus == .dnf {
            let a = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty, let p = book.pageCount else { continue }
            pages[a, default: 0] += p
            counts[a, default: 0] += 1
        }
        guard let top = pages.max(by: { $0.value < $1.value }) else { return nil }
        let bookCount = counts[top.key, default: 0]
        return AuthorStatItem(label: "Most read", author: top.key,
                              value: bookCount == 1 ? "1 book" : "\(bookCount) books",
                              bookCount: bookCount)
    }

    static func mostPages(books: [Book]) -> AuthorStatItem? {
        var pages: [String: Int] = [:]
        var counts: [String: Int] = [:]
        for book in books {
            let a = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty, let p = book.pageCount else { continue }
            pages[a, default: 0] += p
            counts[a, default: 0] += 1
        }
        guard let top = pages.max(by: { $0.value < $1.value }) else { return nil }
        return AuthorStatItem(label: "Most pages", author: top.key,
                              value: "\(top.value.formatted()) pages",
                              bookCount: counts[top.key, default: 0])
    }

    private static func ratingItem(books: [Book], period: StatsPeriod, highest: Bool) -> AuthorStatItem? {
        let isMonthly = period == .monthly
        let minBooks = 1

        struct Entry { var totalQuarters: Int; var count: Int; var ratedCount: Int }
        var map: [String: Entry] = [:]
        for book in books {
            let a = book.author.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !a.isEmpty else { continue }
            var e = map[a, default: Entry(totalQuarters: 0, count: 0, ratedCount: 0)]
            e.count += 1
            if let r = book.personalRatingQuarterStars {
                e.totalQuarters += r
                e.ratedCount += 1
            }
            map[a] = e
        }

        let qualified = map.filter { $0.value.ratedCount >= minBooks }
        guard !qualified.isEmpty else { return nil }

        let sorted = qualified.sorted {
            let avgA = Double($0.value.totalQuarters) / Double($0.value.ratedCount)
            let avgB = Double($1.value.totalQuarters) / Double($1.value.ratedCount)
            return highest ? avgA > avgB : avgA < avgB
        }
        guard let top = sorted.first else { return nil }

        let avg = Double(top.value.totalQuarters) / Double(top.value.ratedCount) / 4.0
        let valueStr = avg.formatted(.number.precision(.fractionLength(1)))
        let label = isMonthly ? (highest ? "Top rated" : "Lowest rated")
                              : (highest ? "Highest avg rating" : "Lowest avg rating")
        return AuthorStatItem(label: label, author: top.key,
                              value: "\(valueStr) ★",
                              bookCount: top.value.count)
    }
}

private struct StatsAuthorsSection: View {
    let books: [Book]
    let scope: StatsBookScope
    let period: StatsPeriod
    let interval: DateInterval?
    let database: AppDatabase

    @State private var mostTimeAuthor: AuthorReadingTime?

    var body: some View {
        let items = computeItems()
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 8), count: 2)
        Group {
        if items.isEmpty {
            Text("No author data for these books.")
                .font(.subheadline)
                .foregroundStyle(AppPalette.secondaryText)
        } else {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppPalette.secondaryText)
                        Text(item.value)
                            .font(.caption.monospacedDigit().weight(.semibold))
                        Text(item.author)
                            .font(.caption)
                            .foregroundStyle(AppPalette.secondaryText)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .modifier(BookCardSurface())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(item.label): \(item.author)")
                    .accessibilityValue(item.value)
                }
            }
        }
        }
        .task(id: "\(scope.id)-\(interval?.start.timeIntervalSince1970 ?? -1)") {
            guard scope == .all, let interval else {
                mostTimeAuthor = nil
                return
            }
            do {
                for try await author in database.observeMostTimeAuthor(in: interval) {
                    mostTimeAuthor = author
                }
            } catch {
                if !Task.isCancelled { mostTimeAuthor = nil }
            }
        }
    }

    private func computeItems() -> [AuthorStatItem] {
        var items: [AuthorStatItem] = []
        switch scope {
        case .finished, .dnf:
            if let i = AuthorStats.mostBooks(books: books) { items.append(i) }
            if let i = AuthorStats.mostPages(books: books) { items.append(i) }
            if let i = AuthorStats.highestRating(books: books, period: period) { items.append(i) }
            if let i = AuthorStats.lowestRating(books: books, period: period) { items.append(i) }
        case .all:
            let finishedBooks = books.filter { $0.finishedReadingAt != nil }
            if period == .allTime {
                if let i = AuthorStats.mostOwned(books: books) { items.append(i) }
            } else if let mostTimeAuthor {
                items.append(AuthorStatItem(label: "Most time with", author: mostTimeAuthor.author,
                                            value: readingDurationLabel(mostTimeAuthor.seconds),
                                            bookCount: 0))
            }
            if let i = AuthorStats.mostPagesRead(books: books) { items.append(i) }
            if let i = AuthorStats.highestRating(books: finishedBooks, period: period) { items.append(i) }
            if let i = AuthorStats.lowestRating(books: finishedBooks, period: period) { items.append(i) }
        default:
            break
        }
        return items
    }
}

private enum StatsBookScope: String, CaseIterable, Identifiable {
    case all, tbr, reading, finished, dnf

    var id: String { rawValue }

    var status: ReadingStatus? {
        switch self {
        case .all: nil
        case .tbr: .tbr
        case .reading: .reading
        case .finished: .finished
        case .dnf: .dnf
        }
    }

    var menuTitle: String {
        switch self {
        case .all: "All Books"
        case .tbr: "TBR"
        case .reading: "Reading"
        case .finished: "Finished"
        case .dnf: "DNF"
        }
    }

    var booksTitle: String {
        switch self {
        case .all: "All Books"
        case .tbr: "TBR Books"
        case .reading: "Reading Books"
        case .finished: "Finished Books"
        case .dnf: "DNF Books"
        }
    }

    var ratingsTitle: String {
        switch self {
        case .all, .finished: "Top 3 Best Books"
        case .reading: "Top Rated Reading Books"
        case .dnf: "Top Rated DNF Books"
        case .tbr: ""
        }
    }

    var showsReadingActivity: Bool { self != .tbr }
    var showsRatings: Bool { self != .tbr && self != .reading }

    func includes(_ book: Book, in interval: DateInterval?) -> Bool {
        guard let interval else { return true }
        let eventDate: Date?
        switch self {
        case .all: eventDate = book.finishedReadingAt ?? book.didNotFinishAt
        case .tbr: eventDate = book.addedAt
        case .reading: eventDate = book.startedReadingAt
        case .finished: eventDate = book.finishedReadingAt
        case .dnf: eventDate = book.didNotFinishAt
        }
        guard let eventDate else { return false }
        return eventDate >= interval.start && eventDate < interval.end
    }
}

private struct StatsBookScopePicker: View {
    @Binding var scope: StatsBookScope

    var body: some View {
        Menu {
            Picker("Books", selection: $scope) {
                ForEach(StatsBookScope.allCases) { option in
                    Text(option.menuTitle).tag(option)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(scope.menuTitle)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(AppPalette.text)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(AppPalette.surface, in: Capsule())
            .overlay { Capsule().stroke(AppPalette.border, lineWidth: 1) }
        }
        .accessibilityLabel("Stats books")
        .accessibilityValue(scope.menuTitle)
    }
}

private struct ReadingTotalsCards: View {
    let interval: DateInterval?
    let scope: StatsBookScope
    let books: [Book]
    let database: AppDatabase

    @State private var totals: ReadingTotals?

    var body: some View {
        VStack(spacing: 8) {
            switch scope {
            case .all, .finished:
                grid(3) {
                    card(scope == .finished ? "Finished Books" : "Books Read", value: eventBooks.count.formatted())
                    pagesCard()
                    card("Avg Rating", value: averageRatingLabel)
                }
                readingListeningCards()
                grid(2) {
                    totalTimeCard()
                    card("Avg Time to Finish", value: medianDurationLabel)
                }
            case .tbr:
                grid(3) {
                    card(interval == nil ? "TBR Books" : "Books Added", value: eventBooks.count.formatted())
                    card("Total Pages", value: totalPageCountLabel)
                    card("Avg. Length", value: averagePageCountLabel, accessibilityTitle: "Average book length")
                }
            case .reading:
                grid(2) {
                    card("Reading Books", value: eventBooks.count.formatted())
                    card("Pages Read", value: pageCountLabel, accessibilityTitle: "Estimated pages read")
                }
                readingListeningCards(includeTotalTime: true)
            case .dnf:
                grid(3) {
                    card("DNF Books", value: eventBooks.count.formatted())
                    pagesCard()
                    card("Avg Rating", value: averageRatingLabel)
                }
                readingListeningCards()
                grid(2) {
                    totalTimeCard()
                    card("Avg Time Before DNF", value: medianDurationLabel)
                }
            }
        }
        .task(id: "\(scope.id)-\(interval?.start.timeIntervalSince1970 ?? -1)") {
            // TBR books haven't been read yet; no time cards, no totals query.
            guard scope != .tbr else {
                totals = nil
                return
            }
            do {
                for try await totals in database.observeReadingTotals(in: interval, status: scope.status) {
                    self.totals = totals
                }
            } catch {
                if !Task.isCancelled { totals = nil }
            }
        }
    }

    private func grid<Content: View>(_ columns: Int, @ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 8), count: columns), spacing: 8) {
            content()
        }
    }

    /// Reading and Listening side by side, shown in every scope except TBR
    /// (not read yet), including zero Listening. Reading scope puts Total
    /// Time on the same row; other scopes pair Total Time with another card
    /// in their layout above.
    @ViewBuilder private func readingListeningCards(includeTotalTime: Bool = false) -> some View {
        grid(includeTotalTime ? 3 : 2) {
            card("Reading", value: totals.map { readingDurationLabel($0.readingSeconds) })
            card("Listening", value: totals.map { readingDurationLabel($0.listeningSeconds) })
            if includeTotalTime {
                totalTimeCard()
            }
        }
    }

    @ViewBuilder private func totalTimeCard() -> some View {
        card("Total Time", value: totals.map { readingDurationLabel($0.readingSeconds + $0.listeningSeconds) })
    }

    private var averageRatingLabel: String? {
        let ratings = eventBooks.compactMap(\.personalRatingQuarterStars)
        guard !ratings.isEmpty else { return nil }
        let average = Double(ratings.reduce(0, +)) / Double(ratings.count) / 4
        return average.formatted(.number.precision(.fractionLength(1))) + " ★"
    }

    @ViewBuilder private func pagesCard() -> some View {
        if scope == .finished {
            // Finished scope counts completed books, so pages are the sum of
            // their page counts (physical/manual/imported included), credited
            // to the period each book was finished in. Session-measured pages
            // remain in All Books scope.
            card("Pages Read", value: finishedPageCountLabel)
        } else {
            card("Pages Read", value: pageCountLabel, accessibilityTitle: "Estimated pages read")
        }
    }

    private var finishedPageCountLabel: String? {
        if eventBooks.isEmpty { return "0" }
        let pageCounts = eventBooks.compactMap(\.pageCount)
        guard !pageCounts.isEmpty else { return nil }
        return pageCounts.reduce(0, +).formatted()
    }

    private var eventBooks: [Book] {
        books.filter { book in
            let eventDate: Date?
            switch scope {
            case .all:
                // Books Read covers Finished + DNF: a DNF book was still read.
                guard book.readingStatus == .finished || book.readingStatus == .dnf else { return false }
                eventDate = book.finishedReadingAt ?? book.didNotFinishAt
            case .finished:
                guard book.readingStatus == .finished else { return false }
                eventDate = book.finishedReadingAt
            case .tbr: eventDate = book.addedAt
            case .reading: eventDate = book.startedReadingAt
            case .dnf: eventDate = book.didNotFinishAt
            }
            guard let interval else { return true }
            guard let eventDate else { return false }
            return eventDate >= interval.start && eventDate < interval.end
        }
    }

    private var pageCountLabel: String? {
        guard let totals else { return nil }
        if totals.readingSeconds == 0 { return "0" }
        guard let pages = totals.pagesRead else { return nil }
        let count = pages.formatted(.number.precision(.fractionLength(0)))
        return pages > 0 ? "≈\(count)" : count
    }

    /// Median calendar time from start to finish (or DNF). Calendar time,
    /// not session time, so books read outside the app with only start and
    /// finish dates still count; median so one abandoned-then-finished book
    /// or same-day import can't drag the number.
    private var medianDurationLabel: String? {
        let durations = eventBooks.compactMap { book -> TimeInterval? in
            guard let startedAt = book.startedReadingAt else { return nil }
            let endedAt = scope == .dnf ? book.didNotFinishAt : book.finishedReadingAt
            guard let endedAt, endedAt >= startedAt else { return nil }
            return endedAt.timeIntervalSince(startedAt)
        }.sorted()
        guard !durations.isEmpty else { return nil }
        let middle = durations.count / 2
        let seconds = durations.count.isMultiple(of: 2)
            ? (durations[middle - 1] + durations[middle]) / 2
            : durations[middle]
        if seconds < 86_400 { return readingDurationLabel(seconds) }
        return Duration.seconds(seconds.rounded()).formatted(
            .units(allowed: [.days, .hours], width: .abbreviated, maximumUnitCount: 2)
        )
    }

    private var averageProgressLabel: String? {
        guard !eventBooks.isEmpty else { return nil }
        let average = eventBooks.reduce(0) { $0 + $1.progression } / Double(eventBooks.count)
        return average.formatted(.percent.precision(.fractionLength(0)))
    }

    private var totalPageCountLabel: String? {
        let pageCounts = eventBooks.compactMap(\.pageCount)
        guard !pageCounts.isEmpty else { return nil }
        return pageCounts.reduce(0, +).formatted()
    }

    private var averagePageCountLabel: String? {
        let pageCounts = eventBooks.compactMap(\.pageCount)
        guard !pageCounts.isEmpty else { return nil }
        return (Double(pageCounts.reduce(0, +)) / Double(pageCounts.count))
            .formatted(.number.precision(.fractionLength(0)))
    }

    private func card(_ title: String, value: String?, accessibilityTitle: String? = nil) -> some View {
        VStack(spacing: 5) {
            Text(value ?? "—")
                .font(.callout.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppPalette.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity)
        .padding(10)
        .modifier(BookCardSurface())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityValue(value ?? "Unavailable")
    }
}

private enum StatsPeriod {
    case allTime, yearly, monthly

    var component: Calendar.Component? {
        switch self {
        case .allTime: nil
        case .yearly: .year
        case .monthly: .month
        }
    }
}

private struct StatsPeriodNavigator: View {
    @Binding var period: StatsPeriod
    @Binding var date: Date

    @Environment(\.calendar) private var calendar

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .overlay(AppPalette.border)
                .accessibilityHidden(true)

            HStack(spacing: 0) {
                periodTab("All time", for: .allTime)
                periodTab("Yearly", for: .yearly)
                periodTab("Monthly", for: .monthly)
            }

            if let component = period.component {
                let unit = component == .year ? "year" : "month"
                HStack(spacing: 12) {
                    periodButton("Previous \(unit)", symbol: "chevron.left", component: component, offset: -1)

                    Text(date, format: component == .year ? .dateTime.year() : .dateTime.month(.wide).year())
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)

                    periodButton("Next \(unit)", symbol: "chevron.right", component: component, offset: 1)
                }
                .frame(maxWidth: 248)
            }
        }
    }

    private func periodTab(_ title: String, for option: StatsPeriod) -> some View {
        let selected = period == option

        return Button {
            period = option
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? AppPalette.text : AppPalette.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.vertical, 8)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .bottom) {
                    if selected {
                        Capsule()
                            .fill(AppPalette.accent)
                            .frame(width: 24, height: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func periodButton(_ label: String, symbol: String, component: Calendar.Component, offset: Int) -> some View {
        Button {
            if let nextDate = calendar.date(byAdding: component, value: offset, to: date) {
                date = nextDate
            }
        } label: {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

private struct LibraryCountChart: View {
    let total: Int
    let counts: [ReadingStatus: Int]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var countLabelSpace: CGFloat = 28
    @State private var barsVisible = false

    private let maxBarHeight: CGFloat = 120

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            column("Total", count: total, color: AppPalette.statsChartColor(at: 0))
            column(ReadingStatus.tbr.label, count: counts[.tbr, default: 0], color: AppPalette.statsChartColor(at: 1))
            column(ReadingStatus.reading.label, count: counts[.reading, default: 0], color: AppPalette.statsChartColor(at: 2))
            column(ReadingStatus.finished.label, count: counts[.finished, default: 0], color: AppPalette.statsChartColor(at: 3))
            column(ReadingStatus.dnf.label, count: counts[.dnf, default: 0], color: AppPalette.statsChartColor(at: 4))
        }
        .background(alignment: .top) {
            Rectangle()
                .fill(AppPalette.border)
                .frame(height: 1)
                .offset(y: maxBarHeight + countLabelSpace)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .onAppear { barsVisible = true }
        .onDisappear { barsVisible = false }
    }

    private func column(_ title: String, count: Int, color: Color) -> some View {
        let barHeight = barsVisible || reduceMotion ? maxBarHeight * CGFloat(count) / CGFloat(max(total, 1)) : 0

        return VStack(spacing: 8) {
            VStack(spacing: 4) {
                Text(count.formatted())
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)

                RoundedRectangle(cornerRadius: 5)
                    .fill(color)
                    .frame(maxWidth: 36)
                    .frame(height: barHeight)
            }
            .frame(height: maxBarHeight + countLabelSpace, alignment: .bottom)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.65), value: barHeight)

            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(AppPalette.secondaryText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(count.formatted())")
    }
}
