import SwiftUI

struct ReadingStreakSummary {
    static let minimumDailySeconds: TimeInterval = 60

    let currentDays: Int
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
        return Self(currentDays: currentDays, hasReadToday: hasReadToday, recentDays: recentDays)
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
                Image(systemName: "flame.fill")
                    .font(.title2)
                    .foregroundStyle(AppPalette.warning)
                    .frame(width: 42, height: 42)
                    .background(AppPalette.secondarySurface, in: Circle())
                    .accessibilityHidden(true)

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
            return "You kept your streak alive today."
        }
        if streak.currentDays == 0 {
            return "Read for 1 minute today to begin."
        }
        return "Read for 1 minute today to reach \(streak.currentDays + 1) days."
    }
}
