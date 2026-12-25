import ImageIO
import SwiftUI
import WidgetKit

@main
struct ReadingTrackerWidgetBundle: WidgetBundle {
    var body: some Widget {
        ContinueReadingWidget()
    }
}

struct ContinueReadingEntry: TimelineEntry {
    let date: Date
    let snapshot: ContinueReadingSnapshot?
}

struct ContinueReadingProvider: TimelineProvider {
    func placeholder(in context: Context) -> ContinueReadingEntry {
        ContinueReadingEntry(date: Date(), snapshot: ContinueReadingSnapshot(
            bookId: "", progression: 0.62, minutesLeft: 200, coverFileName: nil))
    }

    func getSnapshot(in context: Context, completion: @escaping (ContinueReadingEntry) -> Void) {
        completion(ContinueReadingEntry(date: Date(), snapshot: ContinueReadingSnapshot.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ContinueReadingEntry>) -> Void) {
        // The app reloads the widget whenever the snapshot changes;
        // this hourly refresh is only a safety net.
        let entry = ContinueReadingEntry(date: Date(), snapshot: ContinueReadingSnapshot.load())
        let next = Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct ContinueReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ContinueReadingWidget", provider: ContinueReadingProvider()) { entry in
            ContinueReadingWidgetView(entry: entry)
        }
        .configurationDisplayName("Continue Reading")
        .description("Your last opened book: percentage and time left. Tap to keep reading.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

/// Sage & Lantern palette, matching the app's asset catalog (the widget
/// extension can't read the app's assets, so values are duplicated here).
enum WidgetPalette {
    static let background = dynamic(light: 0xFBF7EE, dark: 0x1B211D)
    static let accent = dynamic(light: 0x526D59, dark: 0xA4BEA0)

    private static func dynamic(light: Int, dark: Int) -> Color {
        Color(UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: 1)
        })
    }
}

/// containerBackground is iOS 17+; the deployment target is iOS 16.
private struct WidgetBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) { WidgetPalette.background }
        } else {
            content.padding().background(WidgetPalette.background)
        }
    }
}

struct ContinueReadingWidgetView: View {
    let entry: ContinueReadingEntry
    @Environment(\.widgetFamily) private var family

    private static let accent = WidgetPalette.accent

    var body: some View {
        Group {
            if let snapshot = entry.snapshot {
                content(snapshot)
                    .widgetURL(URL(string: "readingtracker://continue/\(snapshot.bookId)"))
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "book")
                        .font(.title2)
                        .foregroundStyle(Self.accent)
                    Text("Open a book to start")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .modifier(WidgetBackground())
    }

    @ViewBuilder
    private func content(_ snapshot: ContinueReadingSnapshot) -> some View {
        // Clamp before converting: a corrupt snapshot value (NaN,
        // infinite, or huge) must not trap the Int conversion.
        let progression = snapshot.progression.isFinite ? min(max(snapshot.progression, 0), 1) : 0
        let percent = Int((progression * 100).rounded())
        if family == .systemSmall {
            VStack(alignment: .leading, spacing: 0) {
                cover(snapshot)
                HStack(spacing: 8) {
                    Text("\(percent)%")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    ProgressView(value: progression)
                        .tint(Self.accent)
                }
                .padding(.top, 3)
                if let minutesLeft = snapshot.minutesLeft {
                    Text("\(Self.timeLeftText(minutesLeft)) left")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.top, -2)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
        HStack(spacing: 12) {
            cover(snapshot)
            VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("\(percent)%")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        ProgressView(value: progression)
                            .tint(Self.accent)
                    }
                    if let minutesLeft = snapshot.minutesLeft {
                        Text("\(Self.timeLeftText(minutesLeft)) left")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }
            Spacer(minLength: 0)
        }
        }
    }

    @ViewBuilder
    private func cover(_ snapshot: ContinueReadingSnapshot) -> some View {
        let height: CGFloat = family == .systemSmall ? 84 : 104
        if let url = snapshot.coverURL,
           let image = Self.coverImage(at: url) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: height * 2 / 3, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(Self.accent.opacity(0.18))
                .frame(width: height * 2 / 3, height: height)
                .overlay {
                    Image(systemName: "book.closed")
                        .foregroundStyle(Self.accent)
                }
        }
    }

    /// Decodes the cover thumbnail the app wrote into the App Group
    /// container. ImageIO downsamples during decode, so even if the file
    /// on disk is larger than the thumbnail spec (e.g. written by an
    /// older build), the widget never decodes a full-size cover.
    /// Missing or corrupt file returns nil, and the caller shows the
    /// placeholder.
    private static func coverImage(at url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ContinueReadingSnapshot.coverThumbnailMaxPixelDimension,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    static func timeLeftText(_ minutes: Double) -> String {
        // Clamp before converting: a corrupt snapshot value (NaN,
        // infinite, or huge) must not trap the Int conversion.
        let total = minutes.isFinite ? Int(min(max(minutes.rounded(), 1), 1_000_000)) : 1
        if total < 60 { return "\(total)m" }
        let hours = total / 60
        let rest = total % 60
        return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m"
    }
}
