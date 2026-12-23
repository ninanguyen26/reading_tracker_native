import SwiftUI

/// Stopwatch session for a physical book: time the reading, then log the
/// page you reached. The session is persisted as it runs, so locking the
/// phone or the app being killed mid-session doesn't lose it.
struct PhysicalReadingSessionScreen: View {
    let book: Book
    let coverURL: URL?
    let database: AppDatabase
    /// Called with the saved book when the session marks it finished, so the
    /// caller can offer the personal review.
    let onFinished: (Book) -> Void

    @Environment(\.dismiss) private var dismiss

    private struct Segment: Codable {
        var start: Date
        var end: Date
    }

    private struct StoredSession: Codable {
        var segments: [Segment]
        var currentStart: Date?
    }

    @State private var segments: [Segment]
    @State private var currentStart: Date?
    @State private var showingLog = false
    @State private var confirmingDiscard = false
    @State private var endPage: Int
    @State private var endPercent: Double
    @State private var markFinished = true
    @State private var saving = false
    @State private var errorMessage: String?

    init(book: Book, coverURL: URL?, database: AppDatabase, onFinished: @escaping (Book) -> Void) {
        self.book = book
        self.coverURL = coverURL
        self.database = database
        self.onFinished = onFinished
        let stored = Self.loadStored(bookID: book.id)
        _segments = State(initialValue: stored?.segments ?? [])
        _currentStart = State(initialValue: stored?.currentStart ?? Date())
        _endPage = State(initialValue: Self.startPage(for: book))
        _endPercent = State(initialValue: Self.startPercent(for: book))
    }

    private var pageCount: Int? {
        guard let count = book.pageCount, count > 0 else { return nil }
        return count
    }

    private var startPage: Int { Self.startPage(for: book) }
    private var startPercent: Double { Self.startPercent(for: book) }

    private static func startPage(for book: Book) -> Int {
        guard let count = book.pageCount, count > 0 else { return 0 }
        return min(count, max(0, Int((book.progression * Double(count)).rounded())))
    }

    private static func startPercent(for book: Book) -> Double {
        min(100, max(0, (book.progression * 100).rounded()))
    }

    private var sessionStart: Date {
        segments.first?.start ?? currentStart ?? Date()
    }

    private var isRunning: Bool { currentStart != nil }

    private func elapsed(at now: Date) -> TimeInterval {
        let closed = segments.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
        guard let currentStart else { return closed }
        return closed + max(0, now.timeIntervalSince(currentStart))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                BookCoverView(book: book, coverURL: coverURL)
                    .frame(width: 170)
                VStack(spacing: 4) {
                    Text(book.title)
                        .font(.system(.title3, design: .serif).weight(.semibold))
                        .multilineTextAlignment(.center)
                    if !book.author.isEmpty {
                        Text(book.author)
                            .font(.subheadline)
                            .foregroundStyle(AppPalette.secondaryText)
                    }
                    Text(continueLabel)
                        .font(.subheadline)
                        .foregroundStyle(AppPalette.secondaryText)
                        .padding(.top, 4)
                }
                .padding(.horizontal, 24)

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.durationLabel(elapsed(at: context.date)))
                        .font(.system(size: 56, weight: .light, design: .rounded))
                        .monospacedDigit()
                        .accessibilityIdentifier("physical-session-timer")
                        .accessibilityLabel("Reading time \(Self.durationLabel(elapsed(at: context.date)))")
                }

                HStack(spacing: 16) {
                    Button {
                        togglePause()
                    } label: {
                        Label(isRunning ? "Pause" : "Resume",
                              systemImage: isRunning ? "pause.fill" : "play.fill")
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("physical-session-pause")

                    Button {
                        stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .frame(minWidth: 110)
                    }
                    .buttonStyle(AppPrimaryButtonStyle())
                    .accessibilityIdentifier("physical-session-stop")
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppPalette.background)
            .foregroundStyle(AppPalette.text)
            .navigationTitle("Reading Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        confirmingDiscard = true
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Discard session")
                }
            }
            .confirmationDialog("Discard this session?", isPresented: $confirmingDiscard,
                                titleVisibility: .visible) {
                Button("Discard Session", role: .destructive) { discard() }
                Button("Keep Reading", role: .cancel) {}
            } message: {
                Text("The time won't be logged.")
            }
            .sheet(isPresented: $showingLog) {
                logSheet
                    .interactiveDismissDisabled(saving)
            }
            .onAppear { persist() }
        }
    }

    private var continueLabel: String {
        if let pageCount {
            return startPage > 0
                ? "Continue from page \(startPage) of \(pageCount)"
                : "Start from page 1 of \(pageCount)"
        }
        return startPercent > 0
            ? "Continue from \(Int(startPercent))% read"
            : "Start reading"
    }

    // MARK: Log sheet

    private var atEnd: Bool {
        if let pageCount { return endPage >= pageCount }
        return endPercent >= 100
    }

    private var logIsValid: Bool {
        if let pageCount { return endPage >= startPage && endPage <= pageCount }
        return endPercent >= startPercent && endPercent <= 100
    }

    private var logSheet: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Duration", value: Self.durationLabel(elapsed(at: Date())))
                    LabeledContent("Started",
                                   value: "\(sessionStart.usDateString) \(sessionStart.formatted(date: .omitted, time: .shortened))")
                }
                if let pageCount {
                    Section {
                        LabeledContent("Start page", value: "\(max(1, startPage))")
                        HStack {
                            Text("End page")
                            Spacer()
                            TextField("End page", value: $endPage, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 70)
                                .accessibilityIdentifier("physical-session-end-page")
                            Stepper("End page", value: $endPage, in: startPage...pageCount)
                                .labelsHidden()
                        }
                        LabeledContent("Pages read", value: "\(max(0, endPage - startPage))")
                    } footer: {
                        Text("of \(pageCount) pages")
                    }
                } else {
                    Section {
                        LabeledContent("Start", value: "\(Int(startPercent))%")
                        HStack {
                            Text("End")
                            Slider(value: $endPercent, in: startPercent...100, step: 1)
                            Text("\(Int(endPercent))%")
                                .monospacedDigit()
                                .frame(width: 48, alignment: .trailing)
                        }
                    } footer: {
                        Text("Page count unknown, so progress is logged as a percentage.")
                    }
                }
                if atEnd {
                    Section {
                        Toggle("Mark as finished", isOn: $markFinished)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(AppPalette.error)
                    }
                }
            }
            .navigationTitle("Log Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard", role: .destructive) { discard() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || !logIsValid)
                        .accessibilityIdentifier("physical-session-save")
                }
            }
            .onChange(of: endPage) { value in
                if let pageCount { endPage = min(pageCount, max(startPage, value)) }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Actions

    private func togglePause() {
        if let start = currentStart {
            segments.append(Segment(start: start, end: Date()))
            currentStart = nil
        } else {
            currentStart = Date()
        }
        persist()
    }

    private func stop() {
        if let start = currentStart {
            segments.append(Segment(start: start, end: Date()))
            currentStart = nil
        }
        persist()
        showingLog = true
    }

    private func discard() {
        Self.clearStored(bookID: book.id)
        dismiss()
    }

    private func save() {
        saving = true
        errorMessage = nil
        let finished = atEnd && markFinished
        let progression: Double
        let advanced: Double
        if let pageCount {
            progression = Double(endPage) / Double(pageCount)
            advanced = Double(max(0, endPage - startPage)) / Double(pageCount)
        } else {
            progression = endPercent / 100
            advanced = max(0, endPercent - startPercent) / 100
        }
        let sessionSegments = segments.map { (start: $0.start, end: $0.end) }
        Task {
            do {
                let finishedBook = try await database.logPhysicalReadingSession(
                    id: book.id, segments: sessionSegments,
                    progressAdvanced: advanced, progression: progression, finished: finished)
                Self.clearStored(bookID: book.id)
                saving = false
                showingLog = false
                dismiss()
                if let finishedBook { onFinished(finishedBook) }
            } catch {
                saving = false
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Persistence

    private static func storageKey(bookID: String) -> String {
        "physical-reading-session-\(bookID)"
    }

    private static func loadStored(bookID: String) -> StoredSession? {
        guard let data = UserDefaults.standard.data(forKey: storageKey(bookID: bookID)) else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }

    private func persist() {
        let stored = StoredSession(segments: segments, currentStart: currentStart)
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.storageKey(bookID: book.id))
        }
    }

    private static func clearStored(bookID: String) {
        UserDefaults.standard.removeObject(forKey: storageKey(bookID: bookID))
    }

    static func durationLabel(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
