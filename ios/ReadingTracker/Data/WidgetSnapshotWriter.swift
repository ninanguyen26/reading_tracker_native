import Foundation
import ImageIO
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
            removeStaleWidgetCovers(keeping: nil)
            WidgetCenter.shared.reloadAllTimelines()
            return
        }

        let pace = try? await database.readingPaceStats(bookId: book.id)
        let snapshot = ContinueReadingSnapshot(
            bookId: book.id,
            progression: min(max(book.progression, 0), 1),
            minutesLeft: pace.flatMap { minutesLeft(book: book, pace: $0) },
            coverFileName: copyCover(book: book, source: coverURL(book)))
        guard snapshot != ContinueReadingSnapshot.load() else {
            removeStaleWidgetCovers(keeping: snapshot.coverFileName)
            return
        }
        snapshot.save()
        WidgetCenter.shared.reloadAllTimelines()
        // After the save, so the widget never sees a snapshot pointing at
        // a thumbnail that was already deleted.
        removeStaleWidgetCovers(keeping: snapshot.coverFileName)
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

    /// Writes a pre-downscaled cover thumbnail into the App Group
    /// container so the widget extension only ever decodes a small
    /// image. Returns the thumbnail file name, or nil (the widget shows
    /// its placeholder) when there is no readable cover.
    private static func copyCover(book: Book, source: URL?) -> String? {
        guard let container = ContinueReadingSnapshot.groupContainer else { return nil }
        let name = "widget-cover-\(book.id).jpg"
        let destination = container.appendingPathComponent(name)
        guard let source,
              let thumbnail = downscaledCover(at: source),
              let jpeg = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85) else {
            // No usable cover for this book: drop any thumbnail an
            // earlier write left behind so it can't resurface as a
            // stale cover.
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
        do {
            try jpeg.write(to: destination, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    /// Decodes only a thumbnail of the source image: ImageIO downsamples
    /// during decode, so even a multi-megapixel cover is never fully
    /// decoded, and the result's longest edge is at most
    /// `coverThumbnailMaxPixelDimension` pixels. Orientation is applied.
    /// (The previous UIGraphicsImageRenderer resize rendered at screen
    /// scale, so its "400pt" cap wrote thumbnails up to 1200px.)
    private static func downscaledCover(at source: URL) -> CGImage? {
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ContinueReadingSnapshot.coverThumbnailMaxPixelDimension,
        ]
        return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary)
    }

    /// Removes widget cover thumbnails other than `keeping` (all of them
    /// when nil), so switching books or clearing the snapshot doesn't
    /// leave stale covers in the App Group container.
    private static func removeStaleWidgetCovers(keeping: String?) {
        guard let container = ContinueReadingSnapshot.groupContainer,
              let names = try? FileManager.default.contentsOfDirectory(atPath: container.path) else { return }
        for name in names where name.hasPrefix("widget-cover-") && name != keeping {
            try? FileManager.default.removeItem(at: container.appendingPathComponent(name))
        }
    }
}
