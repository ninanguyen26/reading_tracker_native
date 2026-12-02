import SwiftUI

struct ReadingStreakSummary {
    static let minimumDailySeconds: TimeInterval = 60

    let currentDays: Int
    let longestDays: Int
    let hasReadToday: Bool
    let recentDays: [Day]

    struct Day: Identifiable, Equatable {
        let date: Date
        let isComplete: Bool
        let isToday: Bool

        var id: Date { date }
    }

    static func calculate(dailySeconds: [Date: TimeInterval], now: Date, calendar: Calendar) -> Self {
        let today = calendar.startOfDay(for: now)
        let completedDays = Set(dailySeconds.compactMap { date, seconds in
            seconds >= minimumDailySeconds ? calendar.startOfDay(for: date) : nil
        })
        let hasReadToday = completedDays.contains(today)
        let anchor = hasReadToday ? today : calendar.date(byAdding: .day, value: -1, to: today)!
        var currentDays = 0
        var date = anchor
        while completedDays.contains(date) {
            currentDays += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: date) else { break }
            date = previous
        }

        let recentDays = (-6...0).compactMap { offset -> Day? in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            return Day(date: date, isComplete: completedDays.contains(date), isToday: offset == 0)
        }
        var longestDays = 0
        var longestRun = 0
        let sortedDays = completedDays.sorted()
        for day in sortedDays {
            let previous = calendar.date(byAdding: .day, value: -1, to: day)!
            if completedDays.contains(previous) {
                longestRun += 1
            } else {
                longestRun = 1
            }
            longestDays = max(longestDays, longestRun)
        }

        return Self(currentDays: currentDays, longestDays: longestDays, hasReadToday: hasReadToday, recentDays: recentDays)
    }
}

private enum StreakTier: Equatable {
    case none, warm, hot, blazing, inferno, legendary, mythic

    init(currentDays: Int) {
        guard currentDays > 0 else { self = .none; return }
        switch currentDays {
        case 1..<7:    self = .warm
        case 7..<14:   self = .hot
        case 14..<30:  self = .blazing
        case 30..<60:  self = .inferno
        case 60..<100: self = .legendary
        default:       self = .mythic
        }
    }

    var glowColor: Color {
        switch self {
        case .none:      return .clear
        case .warm:      return Color(red: 1.0, green: 0.70, blue: 0.20)
        case .hot:       return Color(red: 1.0, green: 0.50, blue: 0.10)
        case .blazing:   return Color(red: 1.0, green: 0.28, blue: 0.06)
        case .inferno:   return Color(red: 0.95, green: 0.16, blue: 0.04)
        case .legendary: return Color(red: 0.80, green: 0.06, blue: 0.06)
        case .mythic:    return Color(red: 1.0,  green: 0.90, blue: 0.50)
        }
    }

    var innerRadius: CGFloat {
        switch self {
        case .none: return 0;  case .warm: return 4;   case .hot: return 6
        case .blazing: return 8; case .inferno: return 10
        case .legendary: return 13; case .mythic: return 16
        }
    }

    var midRadius: CGFloat {
        switch self {
        case .none: return 0;  case .warm: return 9;   case .hot: return 13
        case .blazing: return 17; case .inferno: return 21
        case .legendary: return 26; case .mythic: return 32
        }
    }

    var outerRadius: CGFloat {
        switch self {
        case .none: return 0;  case .warm: return 15;  case .hot: return 22
        case .blazing: return 29; case .inferno: return 36
        case .legendary: return 44; case .mythic: return 54
        }
    }

    var pulseSpeed: Double {
        switch self {
        case .none, .warm: return 0
        case .hot:         return 1.8
        case .blazing:     return 1.4
        case .inferno:     return 1.1
        case .legendary:   return 0.9
        case .mythic:      return 0.7
        }
    }

    var hasPulse: Bool { pulseSpeed > 0 }

    var flameStyle: AnyShapeStyle {
        switch self {
        case .legendary:
            return AnyShapeStyle(LinearGradient(
                colors: [Color(red: 1.0, green: 0.88, blue: 0.28), Color(red: 1.0, green: 0.45, blue: 0.08)],
                startPoint: .top, endPoint: .bottom
            ))
        case .mythic:
            return AnyShapeStyle(LinearGradient(
                colors: [.white, Color(red: 1.0, green: 0.95, blue: 0.65), Color(red: 1.0, green: 0.45, blue: 0.08)],
                startPoint: .top, endPoint: .bottom
            ))
        default:
            return AnyShapeStyle(AppPalette.warning)
        }
    }
}

struct HomeReadingStreak: View {
    let database: AppDatabase

    @Environment(\.calendar) private var calendar
    @State private var dailySeconds: [Date: TimeInterval]?
    @State private var loadingFailed = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Group {
                if let dailySeconds {
                    streakCard(ReadingStreakSummary.calculate(
                        dailySeconds: dailySeconds,
                        now: context.date,
                        calendar: calendar
                    ))
                } else {
                    loadingCard
                }
            }
        }
        .task(id: calendar.timeZone.identifier) {
            loadingFailed = false
            let allTime = DateInterval(start: .distantPast, end: .distantFuture)
            do {
                for try await seconds in database.observeDailyReadingTime(in: allTime, calendar: calendar) {
                    dailySeconds = seconds
                }
            } catch {
                if !Task.isCancelled { loadingFailed = true }
            }
        }
    }

    private func streakCard(_ streak: ReadingStreakSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                FlameIcon(tier: StreakTier(currentDays: streak.currentDays), isAlive: streak.hasReadToday)

                VStack(alignment: .leading, spacing: 2) {
                    Text(streak.currentDays == 0 ? "Start your streak" : streakTitle(streak.currentDays))
                        .font(.system(.title2, design: .serif).weight(.semibold))
                    Text(streakMessage(streak))
                        .font(.subheadline)
                        .foregroundStyle(AppPalette.secondaryText)
                }
            }

            HStack(spacing: 8) {
                ForEach(streak.recentDays) { day in
                    dayCell(day)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(BookCardSurface())
        .accessibilityIdentifier("home-reading-streak")
    }

    private var loadingCard: some View {
        HStack(spacing: 12) {
            if loadingFailed {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(AppPalette.secondaryText)
                Text("Couldn’t load your reading streak.")
                    .foregroundStyle(AppPalette.secondaryText)
            } else {
                ProgressView()
                Text("Loading reading streak…")
                    .foregroundStyle(AppPalette.secondaryText)
            }
        }
        .font(.subheadline)
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
        .modifier(BookCardSurface())
        .accessibilityIdentifier("home-reading-streak")
    }

    private func dayCell(_ day: ReadingStreakSummary.Day) -> some View {
        VStack(spacing: 6) {
            Text(day.date, format: .dateTime.weekday(.narrow))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(day.isToday ? AppPalette.text : AppPalette.secondaryText)

            ZStack {
                Circle()
                    .fill(day.isComplete ? AppPalette.accent : AppPalette.secondarySurface)
                Circle()
                    .strokeBorder(day.isToday ? AppPalette.warning : AppPalette.border, lineWidth: day.isToday ? 2 : 1)
                if day.isComplete {
                    Image(systemName: "checkmark")
                        .font(.caption2.bold())
                        .foregroundStyle(AppPalette.onAccent)
                }
            }
            .frame(width: 28, height: 28)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(day.date.formatted(date: .complete, time: .omitted) + (day.isToday ? ", today" : ""))
        .accessibilityValue(day.isComplete ? "Reading streak completed" : "Reading streak not completed")
    }

    private func streakTitle(_ days: Int) -> String {
        "\(days) day" + (days == 1 ? "" : "s") + " streak"
    }

    private func streakMessage(_ streak: ReadingStreakSummary) -> String {
        if streak.hasReadToday {
            if streak.longestDays > 0 {
                return "Personal best: \(streak.longestDays) day\(streak.longestDays == 1 ? "" : "s")"
            }
            return "You kept your streak alive today."
        }
        if streak.currentDays == 0 {
            return "Read for 1 minute today to begin."
        }
        return "Read for 1 minute today to reach \(streak.currentDays + 1) days."
    }
}

private struct FlameIcon: View {
    let tier: StreakTier
    let isAlive: Bool

    @State private var glowOpacity: Double = 1.0

    var body: some View {
        Image(systemName: "flame.fill")
            .font(.title2)
            .foregroundStyle(tier.flameStyle)
            .frame(width: 42, height: 42)
            .background(AppPalette.secondarySurface, in: Circle())
            .shadow(color: tier.glowColor.opacity(effectOpacity * 0.60), radius: tier.innerRadius)
            .shadow(color: tier.glowColor.opacity(effectOpacity * 0.35), radius: tier.midRadius)
            .shadow(color: tier.glowColor.opacity(effectOpacity * 0.15), radius: tier.outerRadius)
            .accessibilityHidden(true)
            .onAppear(perform: startAnimation)
            .onChange(of: isAlive) { _ in startAnimation() }
    }

    private var effectOpacity: Double {
        guard tier != .none else { return 0 }
        return (isAlive ? 1.0 : 0.4) * glowOpacity
    }

    private func startAnimation() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { glowOpacity = 1.0 }
        guard tier.hasPulse && isAlive else { return }
        withAnimation(.easeInOut(duration: tier.pulseSpeed).repeatForever(autoreverses: true)) {
            glowOpacity = 0.65
        }
    }
}
