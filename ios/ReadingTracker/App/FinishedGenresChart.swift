import SwiftUI

struct StatsGenreShare: Identifiable {
    enum Category: Hashable {
        case genre(BookGenre)
        case others

        var name: String {
            switch self {
            case .genre(let genre): genre.displayName
            case .others: "Others"
            }
        }
    }

    let category: Category
    let fraction: Double

    var id: Category { category }

    static func distribution(books: [Book]) -> [Self] {
        var categorizedCount = 0
        var weights: [Category: Double] = [:]

        for book in books {
            let genres = Set(book.genres)
            guard !genres.isEmpty else { continue }
            categorizedCount += 1
            let weight = 1 / Double(genres.count)
            for genre in genres { weights[.genre(genre), default: 0] += weight }
        }

        let ranked = weights.map { Self(category: $0.key, fraction: $0.value / Double(categorizedCount)) }
            .sorted { first, second in
                if first.fraction != second.fraction { return first.fraction > second.fraction }
                return first.category.name.localizedStandardCompare(second.category.name) == .orderedAscending
            }
        guard ranked.count > 5 else { return ranked }
        let remainingFraction = ranked.dropFirst(5).reduce(0) { $0 + $1.fraction }
        return Array(ranked.prefix(5)) + [Self(category: .others, fraction: remainingFraction)]
    }
}

struct StatsGenresChart: View {
    let books: [Book]

    var body: some View {
        let shares = StatsGenreShare.distribution(books: books)
        if shares.isEmpty {
            Text("No genre data for these books.")
                .font(.subheadline)
                .foregroundStyle(AppPalette.secondaryText)
        } else {
            VStack(spacing: 16) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { pie(shares) }
                    .frame(maxWidth: 180)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    ForEach(shares) { share in
                        HStack(spacing: 8) {
                            Circle().fill(color(for: share, in: shares)).frame(width: 9, height: 9)
                                .accessibilityHidden(true)
                            Text(share.category.name)
                            Spacer(minLength: 8)
                            Text(share.fraction, format: .percent.precision(.fractionLength(0...1)))
                                .monospacedDigit()
                                .fixedSize()
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func pie(_ shares: [StatsGenreShare]) -> some View {
        var start = 0.0
        let slices = shares.enumerated().map { index, share in
            let end = index == shares.count - 1 ? 1 : start + share.fraction
            defer { start = end }
            return (share, PieSlice(start: start, end: end))
        }

        return ZStack {
            ForEach(slices.indices, id: \.self) { index in
                let (share, slice) = slices[index]
                slice.fill(color(for: share, in: shares))
            }
        }
    }

    private func color(for share: StatsGenreShare, in shares: [StatsGenreShare]) -> Color {
        AppPalette.statsChartColor(at: shares.firstIndex { $0.id == share.id } ?? 0)
    }
}

struct StatsMoodShare: Identifiable {
    enum Category: Hashable {
        case mood(String)
        case others

        var name: String {
            switch self {
            case .mood(let mood): mood.capitalized
            case .others: "Others"
            }
        }
    }

    let category: Category
    let fraction: Double

    var id: Category { category }

    static func distribution(books: [Book]) -> [Self] {
        var categorizedCount = 0
        var weights: [Category: Double] = [:]

        for book in books {
            let moods: Set<String>
            if let personalMoods = book.personalMoods, !personalMoods.isEmpty {
                moods = Set(personalMoods.map(\.rawValue))
            } else {
                moods = Set(BookDetailsText.hardcoverMoods(book.hardcoverMoods ?? []).map { $0.lowercased() })
            }
            guard !moods.isEmpty else { continue }
            categorizedCount += 1
            let weight = 1 / Double(moods.count)
            for mood in moods { weights[.mood(mood), default: 0] += weight }
        }

        let ranked = weights.map { Self(category: $0.key, fraction: $0.value / Double(categorizedCount)) }
            .sorted { first, second in
                if first.fraction != second.fraction { return first.fraction > second.fraction }
                return first.category.name.localizedStandardCompare(second.category.name) == .orderedAscending
            }
        guard ranked.count > 5 else { return ranked }
        let remainingFraction = ranked.dropFirst(5).reduce(0) { $0 + $1.fraction }
        return Array(ranked.prefix(5)) + [Self(category: .others, fraction: remainingFraction)]
    }
}

struct StatsMoodsChart: View {
    let books: [Book]

    var body: some View {
        let shares = StatsMoodShare.distribution(books: books)
        if shares.isEmpty {
            Text("No mood data for these books.")
                .font(.subheadline)
                .foregroundStyle(AppPalette.secondaryText)
        } else {
            VStack(spacing: 16) {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { pie(shares) }
                    .frame(maxWidth: 180)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    ForEach(shares) { share in
                        HStack(spacing: 8) {
                            Circle().fill(color(for: share, in: shares)).frame(width: 9, height: 9)
                                .accessibilityHidden(true)
                            Text(share.category.name)
                            Spacer(minLength: 8)
                            Text(share.fraction, format: .percent.precision(.fractionLength(0...1)))
                                .monospacedDigit()
                                .fixedSize()
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func pie(_ shares: [StatsMoodShare]) -> some View {
        var start = 0.0
        let slices = shares.enumerated().map { index, share in
            let end = index == shares.count - 1 ? 1 : start + share.fraction
            defer { start = end }
            return (share, PieSlice(start: start, end: end))
        }

        return ZStack {
            ForEach(slices.indices, id: \.self) { index in
                let (share, slice) = slices[index]
                slice.fill(color(for: share, in: shares))
            }
        }
    }

    private func color(for share: StatsMoodShare, in shares: [StatsMoodShare]) -> Color {
        AppPalette.statsChartColor(at: shares.firstIndex { $0.id == share.id } ?? 0)
    }
}

private struct PieSlice: Shape {
    let start: Double
    let end: Double

    func path(in rect: CGRect) -> Path {
        if start == 0 && end == 1 { return Path(ellipseIn: rect) }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        path.addRelativeArc(center: center, radius: min(rect.width, rect.height) / 2,
                            startAngle: .degrees(start * 360 - 90), delta: .degrees((end - start) * 360))
        path.closeSubpath()
        return path
    }
}
