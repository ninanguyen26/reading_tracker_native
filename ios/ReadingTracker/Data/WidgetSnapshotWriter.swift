import Foundation
import UIKit
import WidgetKit

/// Keeps the Continue Reading widget fed: last opened unfinished book,
/// its percentage, cover, and estimated time left.
///
/// Time left blends paces by time spent in the book: overall pace under
/// 30 minutes, book-specific pace after 1 hour, weighted in between.
enum WidgetSnapshotWriter {
    static func update(books: [Book], database: AppDatabase, coverURL: (Book) -> URL?) async {
        guard let book = books
            .filter({ $0.lastOpenedAt != nil && $0.readingStatus != .finished && $0.readingStatus != .dnf })
            .max(by: { ($0.lastOpenedAt ?? .distantPast) < ($1.lastOpenedAt ?? .distantPast) })
        else {
            ContinueReadingSnapshot.clear()
            WidgetCenter.shared.reloadAllTimelines()
            return
        }

        let pace = try? await database.readingPaceStats(bookId: book.id)
        let snapshot = ContinueReadingSnapshot(
            bookId: book.id,
            progression: min(max(book.progression, 0), 1),
            minutesLeft: pace.flatMap { minutesLeft(book: book, pace: $0) },
            coverFileName: copyCover(book: book, source: coverURL(book)))
        guard snapshot != ContinueReadingSnapshot.load() else { return }
        snapshot.save()
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func minutesLeft(book: Book, pace: ReadingPaceStats) -> Double? {
        let remaining = 1 - min(max(book.progression, 0), 1)
        guard remaining > 0 else { return 0 }

        // Book pace: fraction of this book per minute.
        let bookRate = pace.bookMeasuredSeconds > 0 && pace.bookProgress > 0
            ? pace.bookProgress / (pace.bookMeasuredSeconds / 60) : nil
        // Overall pace: pages per minute, converted to this book's fraction
        // per minute. Needs this book's page count.
        var overallRate: Double?
        if let pageCount = book.pageCount, pageCount > 0,
           pace.overallMeasuredSeconds > 0, pace.overallPages > 0 {
            overallRate = (pace.overallPages / (pace.overallMeasuredSeconds / 60)) / Double(pageCount)
        }

        let rate: Double?
        switch (bookRate, overallRate) {
        case let (bookRate?, overallRate?):
            // 0 under 30 min in the book, 1 after 1 hour.
            let weight = min(max((pace.bookMeasuredSeconds - 1800) / 1800, 0), 1)
            rate = bookRate * weight + overallRate * (1 - weight)
        case let (bookRate?, nil):
            rate = bookRate
        case let (nil, overallRate?):
            rate = overallRate
        case (nil, nil):
            rate = nil
        }
        guard let rate, rate > 0 else { return nil }
        return remaining / rate
    }

    /// Copies a downscaled cover into the App Group container so the
    /// widget extension can read it.
    private static func copyCover(book: Book, source: URL?) -> String? {
        guard let source, let container = ContinueReadingSnapshot.groupContainer,
              let data = try? Data(contentsOf: source),
              let image = UIImage(data: data) else { return nil }
        let name = "widget-cover-\(book.id).jpg"
        let destination = container.appendingPathComponent(name)
        let maxDimension: CGFloat = 400
        let scale = min(1, maxDimension / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let resized = UIGraphicsImageRenderer(size: size).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return nil }
        do {
            try jpeg.write(to: destination, options: .atomic)
            return name
        } catch {
            return nil
        }
    }
}
