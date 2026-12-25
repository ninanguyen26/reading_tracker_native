import SwiftUI

enum AppTab: String, CaseIterable {
    case home, library, stats, settings

    var title: String {
        switch self {
        case .library: "Books"
        default: rawValue.capitalized
        }
    }
    var symbol: String {
        switch self {
        case .home: "house"
        case .library: "books.vertical"
        case .stats: "chart.bar"
        case .settings: "gearshape"
        }
    }
}

struct AppNavigationBar: View {
    @Binding var selection: AppTab
    var addExpanded: Bool = false
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            tab(.home)
            tab(.library)
            Button(action: onAdd) {
                ZStack {
                    Capsule().fill(.white).frame(width: 1.5, height: 20)
                    Capsule().fill(.white).frame(width: 20, height: 1.5)
                }
                .rotationEffect(addExpanded ? .degrees(45) : .zero)
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: addExpanded)
                .frame(width: 60, height: 60)
                .background(
                    RadialGradient(colors: [AppPalette.addButtonHighlight, AppPalette.addButtonFill, AppPalette.addButtonEdge], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: 60),
                    in: Circle()
                )
                .overlay(Circle().strokeBorder(AppPalette.addButtonEdge, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(addExpanded ? "Close" : "Add Books")
            .offset(y: -10)
            .frame(maxWidth: .infinity)
            tab(.stats)
            tab(.settings)
        }
        .frame(height: 64)
        .background {
            CenterNotch()
                .fill(AppPalette.surface)
                .shadow(color: .black.opacity(0.05), radius: 5, y: -2)
                .ignoresSafeArea(edges: .bottom)
        }
        .padding(.top, 10)
    }

    private func tab(_ tab: AppTab) -> some View {
        Button {
            selection = tab
        } label: {
            VStack(spacing: 5) {
                Image(systemName: selection == tab ? tab.symbol + ".fill" : tab.symbol)
                    .font(.system(size: 22, weight: .regular))
                    .frame(height: 25)
                Text(tab.title)
                    .font(.caption2.weight(selection == tab ? .semibold : .regular))
            }
            .foregroundStyle(selection == tab ? AppPalette.accent : AppPalette.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tab-" + tab.rawValue)
        .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }
}

private struct CenterNotch: Shape {
    func path(in rect: CGRect) -> Path {
        let center = rect.midX
        var path = Path()
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: center - 57, y: 0))
        // Rounded shoulders lead into a circular U, with space around the button.
        path.addCurve(to: CGPoint(x: center - 41, y: 22), control1: CGPoint(x: center - 45, y: 0), control2: CGPoint(x: center - 41, y: 7))
        path.addCurve(to: CGPoint(x: center, y: 63), control1: CGPoint(x: center - 41, y: 44.64), control2: CGPoint(x: center - 22.64, y: 63))
        path.addCurve(to: CGPoint(x: center + 41, y: 22), control1: CGPoint(x: center + 22.64, y: 63), control2: CGPoint(x: center + 41, y: 44.64))
        path.addCurve(to: CGPoint(x: center + 57, y: 0), control1: CGPoint(x: center + 41, y: 7), control2: CGPoint(x: center + 45, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: 0, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Slim control bar for an active voice-read session, shown above the
/// tab bar only while a session is playing, paused, or starting.
/// Transport only — speed/voice stay in the reader. Tapping the bar
/// (outside the buttons) opens the book; X stops the session.
struct VoiceSessionCard: View {
    let book: Book
    let coverURL: URL?
    let chapterTitle: String
    let state: VoiceReadController.State
    let onOpen: () -> Void
    let onTogglePlayPause: () -> Void
    let onSkip: (Double) -> Void
    let onStop: () -> Void

    private var isDownloading: Bool { state == .downloading }

    var body: some View {
        HStack(spacing: 10) {
            BookCoverView(book: book, coverURL: coverURL, showsPlaceholderTitle: false)
                .frame(width: 34, height: 51)
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppPalette.text)
                    .lineLimit(1)
                Text(isDownloading ? "Preparing voice…" : chapterTitle)
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            transportButton("gobackward.30", label: "Rewind 30 seconds", size: 18) {
                onSkip(-30)
            }
            if isDownloading {
                ProgressView()
                    .frame(width: 44, height: 44)
            } else {
                transportButton(state == .playing ? "pause.fill" : "play.fill",
                                label: state == .playing ? "Pause" : "Play", size: 22) {
                    onTogglePlayPause()
                }
            }
            transportButton("goforward.30", label: "Forward 30 seconds", size: 18) {
                onSkip(30)
            }
            Button(action: onStop) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppPalette.secondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop voice reading")
            .accessibilityIdentifier("voice-session-stop")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 7)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppPalette.border.opacity(0.7))
        )
        .shadow(color: .black.opacity(0.08), radius: 8, y: -2)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .accessibilityIdentifier("voice-session-card")
    }

    private func transportButton(_ symbol: String, label: String, size: CGFloat,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundStyle(AppPalette.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDownloading)
        .opacity(isDownloading ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}

struct AppSettingsView: View {
    @ObservedObject private var hardcover = HardcoverAccount.shared
    @State private var settings = ReaderSettingsStore.load()
    @State private var showingPreferences = false
    @State private var showingVoiceReading = false
    @State private var activePalette = HighlightPaletteStore.load()
    @State private var paletteExpanded = false

    var body: some View {
        List {
            Section("Reading") {
                Button { showingPreferences = true } label: {
                    Label("Reading Preferences", systemImage: "textformat.size")
                }
                Button {
                    withAnimation { paletteExpanded.toggle() }
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Highlight Colors")
                            .foregroundStyle(AppPalette.text)
                        HStack(spacing: 10) {
                            HStack(spacing: 5) {
                                ForEach([activePalette.colors.0, activePalette.colors.1, activePalette.colors.2,
                                         activePalette.colors.3, activePalette.colors.4], id: \.self) { hex in
                                    Circle()
                                        .fill(Color(hex: hex))
                                        .frame(width: 20, height: 20)
                                }
                            }
                            Text(activePalette.name)
                                .foregroundStyle(AppPalette.secondaryText)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(AppPalette.secondaryText)
                                .rotationEffect(.degrees(paletteExpanded ? 90 : 0))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if paletteExpanded {
                    ForEach(HighlightPalette.all) { palette in
                        Button {
                            activePalette = palette
                            HighlightPaletteStore.save(palette)
                            paletteExpanded = false
                        } label: {
                            HStack(spacing: 12) {
                                HStack(spacing: 5) {
                                    ForEach([palette.colors.0, palette.colors.1, palette.colors.2,
                                             palette.colors.3, palette.colors.4], id: \.self) { hex in
                                        Circle()
                                            .fill(Color(hex: hex))
                                            .frame(width: 20, height: 20)
                                    }
                                }
                                Text(palette.name)
                                    .foregroundStyle(AppPalette.text)
                                Spacer()
                                if activePalette == palette {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(AppPalette.accent)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listRowBackground(AppPalette.surface)
            Section("Voice Reading") {
                Button { showingVoiceReading = true } label: {
                    Label("Voice Reading", systemImage: "speaker.wave.2")
                }
            }
            .listRowBackground(AppPalette.surface)
            Section("Hardcover") {
                if hardcover.isConnected {
                    HStack(spacing: 12) {
                        AsyncImage(url: hardcover.avatarURL) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Image(systemName: "person.crop.circle.fill")
                                .resizable()
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                        Text("Connected as")
                        Spacer()
                        Text(hardcover.username.map { "@\($0)" } ?? "Hardcover")
                            .foregroundStyle(AppPalette.secondaryText)
                    }
                    .accessibilityIdentifier("hardcover-connected")
                    Button(role: .destructive) {
                        Task { await hardcover.disconnect() }
                    } label: {
                        Text("Disconnect")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .overlay {
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.red.opacity(0.45), lineWidth: 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(hardcover.isBusy)
                    .accessibilityIdentifier("hardcover-disconnect")
                } else {
                    Button {
                        Task { await hardcover.connect() }
                    } label: {
                        Label("Connect Hardcover", systemImage: "link")
                    }
                    .disabled(hardcover.isBusy)
                    .accessibilityIdentifier("hardcover-connect")
                }
                if hardcover.isBusy {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Working…")
                            .foregroundStyle(AppPalette.secondaryText)
                    }
                }
                if let errorMessage = hardcover.errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .listRowBackground(AppPalette.surface)
            .task { await hardcover.refreshProfileIfNeeded() }
            Section("About") {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                Text("Your imported books are stored on this device.")
                    .foregroundStyle(AppPalette.secondaryText)
            }
            .listRowBackground(AppPalette.surface)
        }
        .scrollContentBackground(.hidden)
        .background(AppPalette.background)
        .foregroundStyle(AppPalette.text)
        .onAppear {
            settings = ReaderSettingsStore.load()
            activePalette = HighlightPaletteStore.load()
        }
        .sheet(isPresented: $showingPreferences) {
            ReaderSettingsSheet(settings: $settings, format: .epub)
        }
        .sheet(isPresented: $showingVoiceReading) {
            VoiceReadingSettingsSheet()
                .presentationDetents([.large])
        }
        .onChange(of: settings) { ReaderSettingsStore.save($0) }
    }
}

#if DEBUG
struct AppNavigationBar_Previews: PreviewProvider {
    static var previews: some View {
        ZStack(alignment: .bottom) {
            AppPalette.background.ignoresSafeArea()
            AppNavigationBar(selection: .constant(.library)) {}
        }
        .tint(AppPalette.accent)
        .previewDisplayName("Navigation")
    }
}
#endif
