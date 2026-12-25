import ReadiumShared
import SwiftUI
import UIKit

private let readerToolbarIconSize: CGFloat = 20
private let readerToolbarButtonWidth: CGFloat = 44

struct ReaderScreen: View {
    @StateObject private var model: ReaderModel
    /// Voice read; a singleton so playback survives leaving the reader.
    @ObservedObject private var voice = VoiceReadController.shared
    @State private var showingVoiceDownload = false
    /// Per-book voice choice. `model.book` is immutable, so the picker
    /// writes here (and persists to the DB); start reads this, not the
    /// possibly-stale book value.
    @State private var selectedVoiceID: String
    /// "Read from here" locator waiting on the download prompt.
    @State private var pendingVoiceLocator: Locator?
    @Binding private var readerJump: Locator?
    private let initialLocation: Locator?
    private let onShowDetails: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ReaderSettings.showClockStorageKey) private var showClock = false
    @AppStorage(ReaderSettings.FooterDisplay.storageKey) private var footerDisplay: ReaderSettings.FooterDisplay = .location
    @AppStorage(ReaderSettings.readingSpeedStorageKey) private var readingSpeed = ReaderSettings.defaultReadingSpeed
    @State private var sheet: Sheet?
    /// While dragging the slider, the position it would jump to.
    @State private var scrubbing: Double?
    @State private var scrubCommit: Task<Void, Never>?
    @State private var showingReactionConfirmation = false
    @State private var readerJumpFailed = false
    @State private var reactionSaveFailed = false
    @State private var compactToolbar = false
    @State private var isVisible = false
    /// Chunk identity of the applied voice highlight, so interpolated
    /// position ticks don't re-apply the same decoration.
    @State private var voiceHighlightKey: String?
    /// Last follow target navigated to. Position ticks publish ~3x/sec
    /// with the same chunk-end target; without this, ticks would
    /// repeat-go. Also means a manual page flip away isn't fought
    /// until the next chunk. Cleared on catch-up (sheet close,
    /// foreground, reappear) and whenever follow is gated off.
    @State private var lastVoiceFollowTarget: String?
    @State private var readingSince: Date?
    @State private var readingSessionID = UUID().uuidString

    private var isReading: Bool {
        guard case .ready = model.state else { return false }
        // While voice read is playing (any book) the controller logs the
        // listening time; counting visual reading too would double-count.
        // Paused voice counts as normal reading.
        return isVisible && scenePhase == .active && sheet == nil && model.editing == nil
            && !readerJumpFailed && !reactionSaveFailed && voice.state != .playing
    }

    enum Sheet: Identifiable, Hashable {
        case settings, navigation, search, voiceRead
        case reactions(Locator)
        var id: Self { self }
    }

    init(book: Book, environment: AppEnvironment, initialLocation: Locator?, readerJump: Binding<Locator?>,
         onShowDetails: @escaping () -> Void) {
        _model = StateObject(wrappedValue: ReaderModel(book: book, environment: environment))
        _selectedVoiceID = State(initialValue: book.voiceReadVoice
            ?? UserDefaults.standard.string(forKey: VoiceReadController.defaultVoiceStorageKey)
            ?? "af_heart")
        _readerJump = readerJump
        self.initialLocation = initialLocation
        self.onShowDetails = onShowDetails
    }

    private var palette: ReaderSettings.Palette { model.palette }

    var body: some View {
        lifecycleModifiers(taskModifiers(sheetModifiers(readerBase)))
    }

    private var readerBase: some View {
        ZStack {
            (model.book.format == .pdf ? palette.surround : palette.background).ignoresSafeArea()
            switch model.state {
            case .loading:
                ProgressView()
            case .failed(let message):
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                    Text(message)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(palette.secondaryText)
                .padding(32)
            case .ready(let viewController):
                // The book fills the screen; the toolbars float over it, so
                // showing or hiding them never reflows the page.
                ReaderContainer(viewController: viewController)
                    .ignoresSafeArea()
                    .accessibilityIdentifier("reader-content")
            }
        }
        .overlay(alignment: .top) { topOverlay }
        .overlay(alignment: .topTrailing) { readingClock }
        .overlay(alignment: .topLeading) { sleepTimerCountdown }
        .overlay(alignment: .bottom) { bottomOverlay }
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width < 390
        } action: { compactToolbar = $0 }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                readerToolbar
            }
        }
        .toolbar(model.chromeVisible ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(palette.isDark ? .dark : .light, for: .navigationBar)
        .statusBarHidden(!model.chromeVisible)
        .animation(.easeInOut(duration: 0.2), value: model.chromeVisible)
    }

    private func sheetModifiers<Content: View>(_ content: Content) -> some View {
        content
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .settings:
                ReaderSettingsSheet(settings: $model.settings, format: model.book.format)
            case .navigation:
                NavigationSheet(model: model)
            case .search:
                SearchSheet(model: model)
            case .voiceRead:
                voiceReadSheet
            case .reactions(let location):
                ReactionPicker { kinds in
                    try await saveReactions(kinds, at: location)
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.editing != nil && sheet == nil }, set: { if !$0 { model.editing = nil } })) {
            if let highlight = model.editingHighlight {
                HighlightSheet(model: model, highlight: highlight, focusNote: model.editing?.focusNote ?? false)
                    .id(highlight.id)
            }
        }
    }

    private func taskModifiers<Content: View>(_ content: Content) -> some View {
        content
        .task {
            model.setSystemDark(colorScheme == .dark)
            await model.load(startingAt: initialLocation)
        }
        .task(id: model.navigator == nil ? nil : readerJump) {
            guard model.navigator != nil, let destination = readerJump else { return }
            let jumped = await model.go(to: destination)
            if !Task.isCancelled, readerJump == destination {
                readerJumpFailed = !jumped
                readerJump = nil
            }
        }
        .task(id: showingReactionConfirmation && sheet == nil) {
            guard showingReactionConfirmation, sheet == nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { showingReactionConfirmation = false }
        }
        .alert("Couldn’t open this spot", isPresented: $readerJumpFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn’t save your reaction", isPresented: $reactionSaveFailed) {
            Button("OK", role: .cancel) {}
        }
        .alert(voiceDownloadPromptTitle,
               isPresented: $showingVoiceDownload) {
            Button("Download") {
                let pending = pendingVoiceLocator
                pendingVoiceLocator = nil
                startVoiceRead(from: pending)
            }
            Button("Cancel", role: .cancel) { pendingVoiceLocator = nil }
        }
        .alert("Voice read failed", isPresented: voiceFailureBinding) {
            Button("OK", role: .cancel) { voice.clearFailure() }
        } message: {
            Text(voice.failureMessage ?? "")
        }
    }

    private func lifecycleModifiers<Content: View>(_ content: Content) -> some View {
        content
        .onChange(of: colorScheme) { _, newValue in model.setSystemDark(newValue == .dark) }
        .onChange(of: voice.position) { _, _ in followVoiceRead() }
        .onChange(of: voice.state) { _, _ in updateVoiceHighlight() }
        .onChange(of: voice.bookID) { _, _ in updateVoiceHighlight() }
        .onChange(of: sheet) { _, newSheet in
            // Catch up to the voice once a sheet closes; followVoiceRead
            // itself no-ops while a sheet is open.
            if newSheet == nil {
                followVoiceRead(force: true)
            }
        }
        .onChange(of: model.readFromRequest) { _, request in
            guard let request else { return }
            model.readFromRequest = nil
            handleReadFromHere(request)
        }
        .onAppear {
            isVisible = true
            followVoiceRead(force: true)
        }
        .onDisappear {
            isVisible = false
            endReadingSession()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                endReadingSession()
            } else {
                followVoiceRead(force: true)
            }
        }
        .onChange(of: isReading) { _, reading in
            model.tracksReadingProgress = reading
            if reading {
                readingSince = Date()
            } else {
                saveReadingTime(continues: false)
            }
        }
        .task(id: isReading) {
            guard isReading else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled, isReading else { return }
                saveReadingTime(continues: true)
            }
        }
    }

    private var topOverlay: some View {
        VStack(spacing: 0) {
            if model.chromeVisible {
                Text(model.book.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar, ignoresSafeAreaEdges: .top)
                    .environment(\.colorScheme, palette.isDark ? .dark : .light)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("reader-title")
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if model.search.selected != nil && sheet == nil {
                searchChip
                    .padding(.top, model.chromeVisible ? 8 : 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    /// Clock only while reading (chrome hidden): top-right, up in
    /// the status-bar region out of the safe area so it never sits
    /// over page text. With chrome shown the system clock top-left
    /// suffices, so no app clock then. The status bar itself is
    /// hidden while reading, so this row is empty space. Top
    /// padding 20 puts the caption roughly on the system clock's
    /// row (Dynamic Island center) without clipping at the edge.
    @ViewBuilder
    private var readingClock: some View {
        if !model.chromeVisible {
            readerClock
                .font(.caption2)
                .foregroundStyle(palette.secondaryText)
                .padding(.horizontal, 64)
                .padding(.top, 20)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    /// Sleep-timer countdown opposite the clock: top-left, only
    /// while reading (chrome hidden), same typography/padding.
    /// Minutes timers only; end-of-chapter has no number to show.
    @ViewBuilder
    private var sleepTimerCountdown: some View {
        if !model.chromeVisible, let remaining = voice.sleepTimerRemaining {
            HStack(spacing: 4) {
                Image(systemName: "moon.fill")
                Text(sleepCountdownLabel(remaining))
                    .monospacedDigit()
            }
                .font(.caption2)
                .foregroundStyle(palette.secondaryText)
                .padding(.horizontal, 64)
                .padding(.top, 20)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
                .transition(.opacity)
                .accessibilityLabel("Sleep timer")
                .accessibilityValue(sleepCountdownLabel(remaining))
                .accessibilityIdentifier("voice-read-sleep-countdown")
        }
    }

    private func sleepCountdownLabel(_ remaining: TimeInterval) -> String {
        let total = max(0, Int(remaining.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private var bottomOverlay: some View {
        VStack(spacing: 8) {
            if showingReactionConfirmation, sheet == nil {
                Label("Reaction saved", systemImage: "checkmark")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .environment(\.colorScheme, palette.isDark ? .dark : .light)
                    .allowsHitTesting(false)
            }
            if model.chromeVisible, case .ready = model.state {
                bottomBar.transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                footer
            }
        }
    }

    private var voiceFailureBinding: Binding<Bool> {
        Binding(
            get: { voice.failureMessage != nil && voice.bookID == model.book.id },
            set: { if !$0 { voice.clearFailure() } }
        )
    }

    private func saveReadingTime(continues: Bool) {
        guard let start = readingSince else { return }
        let end = Date()
        readingSince = continues ? end : nil
        let database = model.environmentDatabase
        let bookID = model.book.id
        let sessionID = readingSessionID
        let progressAdvanced = model.takeReadingProgress()
        Task {
            try? await database.recordReading(id: bookID, from: start, to: end,
                                              sessionID: sessionID, progressAdvanced: progressAdvanced)
        }
    }

    private func endReadingSession() {
        model.tracksReadingProgress = false
        saveReadingTime(continues: false)
        readingSessionID = UUID().uuidString
    }

    private var readerToolbar: some View {
        HStack(spacing: 0) {
            if compactToolbar {
                Menu {
                    detailsButton
                        .labelStyle(.titleAndIcon)
                    settingsButton
                        .labelStyle(.titleAndIcon)
                } label: {
                    toolbarLabel("Reader Options", systemImage: "ellipsis")
                }
            } else {
                detailsButton
            }
            Button { sheet = .search } label: {
                toolbarLabel("Search", systemImage: "magnifyingglass")
            }
            .disabled(!model.isSearchable)
            Button { sheet = .navigation } label: {
                toolbarLabel("Contents and Bookmarks", systemImage: "list.bullet")
            }
            if !compactToolbar {
                settingsButton
            }
            bookmarkButton
            ReactionToolbarButton(
                isEnabled: model.locator != nil,
                onOpen: openReactionPicker,
                onQuickPick: saveQuickReaction
            )
            .frame(width: readerToolbarButtonWidth, height: 44)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var detailsButton: some View {
        Button(action: onShowDetails) {
            toolbarLabel("Book Details", systemImage: "info.circle")
        }
    }

    private var settingsButton: some View {
        Button { sheet = .settings } label: {
            toolbarLabel("Reading Settings", systemImage: "textformat.size")
        }
    }

    private func toolbarLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .font(.system(size: readerToolbarIconSize))
                .frame(width: readerToolbarButtonWidth, height: 44)
                .contentShape(Rectangle())
        }
    }

    private var bookmarkButton: some View {
        let bookmarked = model.currentBookmark != nil
        return Button { model.toggleBookmark() } label: {
            Image(systemName: bookmarked ? "bookmark.fill" : "bookmark")
                .font(.system(size: readerToolbarIconSize))
                .frame(width: readerToolbarButtonWidth, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.locator == nil)
        .accessibilityLabel(bookmarked ? "Remove Bookmark" : "Add Bookmark")
    }

    private func openReactionPicker() {
        guard let location = model.locator else { return }
        showingReactionConfirmation = false
        sheet = .reactions(location)
    }

    private func saveQuickReaction(_ kind: ReactionKind) {
        guard let location = model.locator else { return }
        Task {
            do {
                try await saveReactions([kind], at: location)
            } catch {
                reactionSaveFailed = true
            }
        }
    }

    private func saveReactions(_ kinds: Set<ReactionKind>, at location: Locator) async throws {
        showingReactionConfirmation = false
        try await model.saveReactions(kinds, at: location)
        showingReactionConfirmation = true
    }

    private var searchChip: some View {
        HStack(spacing: 0) {
            Button { sheet = .search } label: {
                Label("Results for “\(model.search.query)”", systemImage: "magnifyingglass")
                    .font(.footnote.weight(.medium))
                    .padding(.leading, 12)
                    .padding(.vertical, 8)
            }
            Button { model.clearSearch() } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .padding(10)
            }
            .accessibilityLabel("Clear Search")
        }
        .foregroundStyle(.primary)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    /// Shown with the toolbar: full-width position slider, voice
    /// controls on their own row (speed/voice left, transport
    /// right), chapter/progress line below. Unsupported books
    /// get the slider and chapter line only.
    private var bottomBar: some View {
        VStack(spacing: 2) {
            Slider(
                value: Binding(get: { scrubbing ?? model.progression }, set: { scrub(to: $0) }),
                in: 0...1
            ) { editing in
                if !editing { commitScrub() }
            }
            .accessibilityLabel("Position in book")
            .accessibilityIdentifier("position-slider")
            if voiceSupported {
                HStack(spacing: 0) {
                    HStack(spacing: 4) {
                        voiceSpeedMenu
                        voicePickerButton
                        sleepTimerMenu
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        voiceSkipButton(seconds: -30, systemImage: "gobackward.30",
                                        label: "Rewind 30 seconds",
                                        identifier: "voice-read-rewind")
                        voiceReadButton
                        voiceSkipButton(seconds: 30, systemImage: "goforward.30",
                                        label: "Forward 30 seconds",
                                        identifier: "voice-read-forward")
                    }
                }
            }
            HStack {
                Text(model.chapterTitle ?? "")
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let scrubbing {
                    progressText(scrubbing.formatted(.percent.precision(.fractionLength(0))))
                        .accessibilityIdentifier("reader-progress")
                } else {
                    footerProgress()
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .background(.bar, ignoresSafeAreaEdges: .bottom)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
    }

    // MARK: Voice read

    /// Kokoro variant for this book, or nil when the book's language is
    /// unsupported (no voice read controls). Unknown language is English.
    private var voiceVariant: VoiceReadVariant? {
        VoiceReadVariant.variant(forLanguageTag: model.book.languages.first)
    }

    private var voiceSupported: Bool {
        model.book.format == .epub && voiceVariant != nil
    }

    /// Download consent prompt for this book's language variant.
    /// Each variant is its own ~100MB download, so a non-English
    /// book prompts (naming its language) even when the English
    /// model is already on disk. English wording is unchanged.
    /// Cancelling starts nothing and leaves any current session
    /// untouched; pressing play again re-prompts.
    private var voiceDownloadPromptTitle: String {
        let sizeMB = VoiceReadController.modelDownloadSizeMB
        guard let variant = voiceVariant, variant != .english else {
            return "Download voice model (\(sizeMB)MB) to use voice read?"
        }
        return "Download \(variant.displayName) voice model (\(sizeMB)MB) to use voice read?"
    }

    /// True when this book's language variant is already downloaded,
    /// so voice read can start without the consent prompt.
    private var voiceVariantDownloaded: Bool {
        guard let variant = voiceVariant else { return false }
        return voice.isModelDownloaded(for: variant)
    }

    @ViewBuilder
    private var voiceReadButton: some View {
        if voiceSupported {
            let isThisBook = voice.bookID == model.book.id
            Button {
                if isThisBook, voice.state == .playing {
                    voice.togglePlayPause()
                } else if isThisBook, voice.state == .paused,
                          !pausedVoiceDivergedFromCurrentPage {
                    // Still on the paused page: resume mid-chunk.
                    voice.togglePlayPause()
                } else if voiceVariantDownloaded {
                    // Idle, another book, or paused but the reader has
                    // moved elsewhere: start from the current page.
                    startVoiceRead()
                } else {
                    // This book's language variant isn't downloaded
                    // yet (the English model being present doesn't
                    // cover it): ask before downloading ~100MB.
                    showingVoiceDownload = true
                }
            } label: {
                if isThisBook, voice.state == .downloading {
                    ProgressView()
                        .controlSize(.regular)
                        .frame(width: 52, height: 44)
                } else {
                    Image(systemName: isThisBook && voice.state == .playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 28))
                        .frame(width: 52, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(model.locator == nil || model.publication == nil
                      || (isThisBook && voice.state == .downloading))
            .accessibilityLabel(isThisBook && voice.state == .playing ? "Pause voice read" : "Start voice read")
            .accessibilityIdentifier("voice-read-button")
        }
    }

    /// ±30s skip, same mechanism as the lock-screen controls. Only
    /// meaningful while this book is playing/paused; disabled otherwise
    /// (idle, another book, or downloading).
    private func voiceSkipButton(seconds: Double, systemImage: String,
                                 label: String, identifier: String) -> some View {
        let isThisBookActive = voice.bookID == model.book.id
            && (voice.state == .playing || voice.state == .paused)
        return Button {
            voice.skip(seconds: seconds)
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 22))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!isThisBookActive)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    /// True when the reader has moved away from the paused voice spot,
    /// so pressing play should start from the current page instead of
    /// resuming the paused chunk. Asymmetric because the locator is
    /// the page start (scroll: viewport top) while the voice position
    /// is the audible spot inside that page: on the paused page the
    /// locator sits at or before the audible spot, up to one page
    /// span behind it. Moving forward puts the locator past the
    /// audible spot; moving back puts it more than a page span
    /// behind. Page span uses the same ~1400-char estimate as scroll
    /// follow; the forward tolerance is half a chunk (~100 chars)
    /// to absorb locator-vs-extracted-text progression mismatch.
    private var pausedVoiceDivergedFromCurrentPage: Bool {
        guard let position = voice.position, let locator = model.locator
        else { return false }
        if locator.href.removingFragment().string != position.href {
            return true
        }
        guard let current = locator.locations.progression else { return false }
        let charCount = Double(max(position.resourceCharCount, 1))
        let pageSpan = min(0.5, max(0.002,
            (1400 / max(model.settings.fontSize, 0.1)) / charCount))
        let forwardTolerance = max(0.0005, 100 / charCount)
        let audible = position.audibleProgression
        return current > audible + forwardTolerance
            || current < audible - pageSpan
    }

    private func startVoiceRead(from override: Locator? = nil) {
        guard voiceSupported, let publication = model.publication,
              let locator = override ?? model.locator else { return }
        let book = model.book
        let chapterTitle = override?.title ?? model.chapterTitle
        let voiceID = selectedVoiceID
        Task {
            await voice.start(
                bookID: book.id,
                bookTitle: book.title,
                chapterTitle: chapterTitle,
                language: book.languages.first,
                voiceID: voiceID,
                database: model.environmentDatabase,
                publication: publication,
                href: locator.href,
                progression: locator.locations.progression ?? 0,
                coverURL: book.coverFileName.map {
                    BookStorage.default.url(for: $0)
                }
            )
        }
    }

    /// "Read from here": start at the selection, through the download
    /// prompt first when this book's language variant isn't on disk
    /// yet. Inert for PDF and unsupported languages (the menu item
    /// is shared with those).
    private func handleReadFromHere(_ locator: Locator) {
        guard voiceSupported else { return }
        let isThisBookActive = voice.bookID == model.book.id
            && (voice.state == .playing || voice.state == .paused)
        if voiceVariantDownloaded || isThisBookActive {
            startVoiceRead(from: locator)
        } else {
            pendingVoiceLocator = locator
            showingVoiceDownload = true
        }
    }

    private func speedLabel(_ speed: Double) -> String {
        speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private var voiceSpeedMenu: some View {
        Menu {
            ForEach(VoiceReadController.speedSteps, id: \.self) { step in
                Button {
                    voice.setSpeed(step)
                } label: {
                    if step == voice.speed {
                        Label(speedLabel(step), systemImage: "checkmark")
                    } else {
                        Text(speedLabel(step))
                    }
                }
            }
        } label: {
            Text(speedLabel(voice.speed))
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Voice read speed")
        .accessibilityValue(speedLabel(voice.speed))
        .accessibilityIdentifier("voice-read-speed")
    }

    private var voicePickerButton: some View {
        Button { sheet = .voiceRead } label: {
            Image(systemName: "person.wave.2")
                .font(.system(size: 18))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Voice read voice")
        .accessibilityIdentifier("voice-read-voice")
    }

    /// Sleep timer: moon fills and tints accent while a timer is
    /// armed. Countdown itself lives top-left while reading.
    private var sleepTimerMenu: some View {
        Menu {
            Button {
                voice.setSleepTimer(.off)
            } label: {
                if voice.sleepTimer == .off {
                    Label("Off", systemImage: "checkmark")
                } else {
                    Text("Off")
                }
            }
            ForEach(VoiceReadController.sleepTimerMinuteSteps, id: \.self) { minutes in
                Button {
                    voice.setSleepTimer(.minutes(minutes))
                } label: {
                    if voice.sleepTimer == .minutes(minutes) {
                        Label("\(minutes) min", systemImage: "checkmark")
                    } else {
                        Text("\(minutes) min")
                    }
                }
            }
            Button {
                voice.setSleepTimer(.endOfChapter)
            } label: {
                if voice.sleepTimer == .endOfChapter {
                    Label("End of chapter", systemImage: "checkmark")
                } else {
                    Text("End of chapter")
                }
            }
        } label: {
            Image(systemName: voice.sleepTimer == .off ? "moon" : "moon.fill")
                .font(.system(size: 18))
                .foregroundStyle(voice.sleepTimer == .off
                    ? Color.primary : AppPalette.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("Sleep timer")
        .accessibilityIdentifier("voice-read-sleep-timer")
    }

    private var voiceReadSheet: some View {
        NavigationStack {
            Form {
                Section {
                    VoicePickerView(selectedVoiceID: selectedVoiceID, onSelect: selectVoice)
                } header: {
                    Text("Voice")
                } footer: {
                    if voiceVariant != .english {
                        Text("Voice choice applies to English books. This book is read in its language's default voice.")
                    }
                }
                if voice.bookID == model.book.id,
                   voice.state == .playing || voice.state == .paused {
                    Section {
                        Button("Stop voice read", role: .destructive) {
                            voice.stop()
                        }
                    }
                }
            }
            .navigationTitle("Voice Read")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { sheet = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func selectVoice(_ voiceID: String) {
        selectedVoiceID = voiceID
        let database = model.environmentDatabase
        let bookID = model.book.id
        Task { try? await database.setVoiceReadVoice(id: bookID, voice: voiceID) }
        // Live-switch when this book is the one playing/paused (the
        // controller itself ignores this for non-English variants);
        // otherwise the persisted choice applies on next start.
        if voice.bookID == bookID, voice.state == .playing || voice.state == .paused {
            voice.setVoice(voiceID)
        }
    }

    /// Keeps the spoken-chunk highlight in sync: shown only while this
    /// book is playing/paused, cleared when idle/stopped/other book.
    private func updateVoiceHighlight() {
        if voice.bookID == model.book.id,
           voice.state == .playing || voice.state == .paused,
           let position = voice.position {
            // Highlight stays on the audible chunk; interpolated ticks
            // inside the same chunk must not re-apply the decoration.
            let key = "\(position.href)|\(position.progression)|\(position.text)"
            guard key != voiceHighlightKey else { return }
            voiceHighlightKey = key
            model.setVoiceHighlight(position)
        } else {
            voiceHighlightKey = nil
            model.setVoiceHighlight(nil)
        }
    }

    /// Follows voice read on every position publish (~3x/sec while
    /// playing, interpolated inside the chunk), on reappearing, and on
    /// returning to foreground. Playing only: while paused, manual
    /// navigation is never fought or snapped back (the highlight
    /// stays on the paused chunk via updateVoiceHighlight). No
    /// navigation while a sheet is open, scrubbing, or editing.
    /// Non-animated so the highlight decoration
    /// can't interrupt the turn; highlight applied after navigation,
    /// so callers don't pair this with updateVoiceHighlight().
    ///
    /// Pages mode: navigate to the chunk's end progression (the
    /// mechanism that flipped reliably, ~1 sentence late); Readium
    /// snaps to the page containing it. The positions/page-range
    /// version never flipped — positions progression and extracted-
    /// text progression are different units. Scroll mode: only scroll
    /// when the audible position nears the visible bottom, landing
    /// the chunk ~30% down the screen instead of pinned to the top
    /// edge every chunk. `force` clears the last-target dedupe for
    /// catch-up after a sheet/foreground/reappear.
    private func followVoiceRead(force: Bool = false) {
        if force { lastVoiceFollowTarget = nil }
        guard isVisible, scenePhase == .active, sheet == nil, scrubbing == nil,
              model.editing == nil, voice.bookID == model.book.id,
              voice.state == .playing,
              let position = voice.position
        else {
            lastVoiceFollowTarget = nil
            updateVoiceHighlight()
            return
        }
        let audible = position.audibleProgression
        let current = model.locator
        let sameResource = current?.href.removingFragment().string == position.href
        let currentProgression = sameResource ? current?.locations.progression : nil
        let targetProgression: Double?
        if model.settings.scroll {
            // Visible span estimate: ~1400 chars at font size 1.0.
            let span = min(0.5, max(0.002,
                (1400 / max(model.settings.fontSize, 0.1))
                    / Double(max(position.resourceCharCount, 1))))
            if let top = currentProgression,
               audible >= top, audible < top + span * 0.75 {
                targetProgression = nil // comfortably in view
            } else {
                targetProgression = max(0, position.progression - span * 0.3)
            }
        } else {
            // Chunk end, not audible spot: navigating to the audible
            // progression every tick fights Readium's page snapping;
            // chunk end flips once per chunk, ~1 sentence late.
            if let currentProgression,
               abs(currentProgression - position.endProgression) < 0.0005 {
                targetProgression = nil
            } else {
                targetProgression = position.endProgression
            }
        }
        guard let targetProgression else {
            updateVoiceHighlight()
            return
        }
        let targetKey = "\(position.href)|\(targetProgression)"
        guard targetKey != lastVoiceFollowTarget else {
            updateVoiceHighlight()
            return
        }
        lastVoiceFollowTarget = targetKey
        let json: [String: Any] = [
            "href": position.href,
            "type": position.mediaType,
            "locations": ["progression": targetProgression],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let string = String(data: data, encoding: .utf8),
              let target = try? Locator(jsonString: string)
        else {
            updateVoiceHighlight()
            return
        }
        Task {
            _ = await model.go(to: target, animated: false)
            updateVoiceHighlight()
        }
    }

    /// Jumps once the slider settles. Not every way of moving a slider ends with
    /// an editing callback (VoiceOver adjustments, for one), so a short pause counts too.
    private func scrub(to value: Double) {
        scrubbing = value
        scrubCommit?.cancel()
        scrubCommit = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            if !Task.isCancelled { commitScrub() }
        }
    }

    private func commitScrub() {
        scrubCommit?.cancel()
        guard let target = scrubbing else { return }
        model.go(toProgression: target)
        scrubbing = nil
    }

    /// Always-visible position line, like a Kindle's footer.
    private var footer: some View {
        HStack(alignment: .bottom, spacing: 12) {
            Text(model.chapterTitle ?? "")
                .lineLimit(1)
                .allowsHitTesting(false)
            Spacer(minLength: 8)
            footerProgress(topHitPadding: 24)
        }
        .font(.caption2)
        .foregroundStyle(palette.secondaryText)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
        .allowsHitTesting(model.book.format == .epub)
    }

    @ViewBuilder
    private var readerClock: some View {
        if showClock {
            TimelineView(.everyMinute) { context in
                let time = context.date.formatted(.dateTime.hour().minute())
                progressText(time)
                    .accessibilityLabel("Current time")
                    .accessibilityValue(time)
                    .accessibilityIdentifier("reader-clock")
            }
            .layoutPriority(1)
            .allowsHitTesting(false)
        }
    }

    private var footerLabel: String {
        switch footerDisplay {
        case .location: model.progressLabel
        case .chapter: model.readingTimeLabel(inChapter: true, wordsPerMinute: readingSpeed)
        case .book: model.readingTimeLabel(inChapter: false, wordsPerMinute: readingSpeed)
        }
    }

    @ViewBuilder
    private func footerProgress(topHitPadding: CGFloat = 0) -> some View {
        if model.book.format == .epub, model.locator != nil {
            Button {
                footerDisplay = footerDisplay.next
            } label: {
                progressText(footerLabel)
                    .padding(.top, topHitPadding)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Cycles through chapter time, book time, and location")
            .accessibilityIdentifier("reader-progress")
            .layoutPriority(1)
        } else {
            progressText(model.progressLabel)
                .accessibilityIdentifier("reader-progress")
        }
    }

    private func progressText(_ label: String) -> some View {
        Text(label)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

/// UIKit handles the menu gesture alongside the button's regular tap.
private struct ReactionToolbarButton: UIViewRepresentable {
    let isEnabled: Bool
    let onOpen: () -> Void
    let onQuickPick: (ReactionKind) -> Void

    final class Coordinator {
        var onOpen: () -> Void
        var onQuickPick: (ReactionKind) -> Void

        init(button: ReactionToolbarButton) {
            onOpen = button.onOpen
            onQuickPick = button.onQuickPick
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(button: self) }

    func makeUIView(context: Context) -> UIButton {
        let coordinator = context.coordinator
        let button = UIButton(type: .system, primaryAction: UIAction { [weak coordinator] _ in
            coordinator?.onOpen()
        })
        let symbolSize = UIImage.SymbolConfiguration(pointSize: readerToolbarIconSize)
        button.setImage(UIImage(systemName: "face.smiling", withConfiguration: symbolSize), for: .normal)
        button.accessibilityLabel = "Log Reactions"
        button.accessibilityHint = "Touch and hold to save one reaction."
        button.menu = UIMenu(children: ReactionKind.allCases.map { kind in
            UIAction(title: "\(kind.emoji) \(kind.label)") { [weak coordinator] _ in
                coordinator?.onQuickPick(kind)
            }
        })
        button.showsMenuAsPrimaryAction = false
        button.preferredMenuElementOrder = .fixed
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.isEnabled = isEnabled
        context.coordinator.onOpen = onOpen
        context.coordinator.onQuickPick = onQuickPick
    }
}
