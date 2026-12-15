import SwiftUI

/// All saved sessions for a book, newest first. Swipe to delete, tap to
/// edit. Editing or deleting the most recent session also moves the book's
/// progression (see `AppDatabase.deleteReadingSession`); older sessions
/// affect stats only.
struct ReadingSessionsSheet: View {
    let book: Book
    let onBookChanged: (Book) -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [ReadingSession]?
    @State private var loadFailed = false
    @State private var editingSession: ReadingSession?
    @State private var sessionToDelete: ReadingSession?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let sessions {
                    if sessions.isEmpty {
                        Text("No reading sessions yet.")
                            .foregroundStyle(AppPalette.secondaryText)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            ForEach(sessions) { session in
                                Button { editingSession = session } label: {
                                    sessionRow(session)
                                }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        sessionToDelete = session
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                } else if loadFailed {
                    Text("Couldn’t load sessions.")
                        .foregroundStyle(AppPalette.error)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(AppPalette.background)
            .foregroundStyle(AppPalette.text)
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $editingSession) { session in
                ReadingSessionEditSheet(book: book, session: session,
                                        isLatest: session.id == sessions?.first?.id) { updated in
                    onBookChanged(updated)
                }
            }
            .confirmationDialog("Delete this session?", isPresented: deleteConfirmation,
                                titleVisibility: .visible, presenting: sessionToDelete) { session in
                Button("Delete Session", role: .destructive) { delete(session) }
                Button("Cancel", role: .cancel) {}
            } message: { session in
                Text(session.id == sessions?.first?.id
                     ? "This is the most recent session, so the book's progress will roll back to where it started."
                     : "Only your reading stats will change.")
            }
            .alert("Something went wrong", isPresented: errorAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .task(id: book.id) {
                do {
                    for try await update in environment.database.observeReadingSessions(id: book.id) {
                        sessions = update
                    }
                } catch {
                    if !Task.isCancelled { loadFailed = true }
                }
            }
        }
        .presentationDetents([.large])
    }

    private var deleteConfirmation: Binding<Bool> {
        Binding(get: { sessionToDelete != nil },
                set: { if !$0 { sessionToDelete = nil } })
    }

    private var errorAlert: Binding<Bool> {
        Binding(get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })
    }

    private func sessionRow(_ session: ReadingSession) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.startedAt, format: .dateTime.month(.abbreviated).day().year())
                    .font(.subheadline.weight(.semibold))
                Text(session.startedAt, format: .dateTime.hour().minute())
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(PhysicalReadingSessionScreen.durationLabel(session.seconds))
                    .font(.subheadline)
                    .monospacedDigit()
                Text(pagesLabel(session))
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(AppPalette.secondaryText)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func pagesLabel(_ session: ReadingSession) -> String {
        guard let advanced = session.progressAdvanced else { return "— pages" }
        if let pageCount = book.pageCount, pageCount > 0 {
            let pages = Int((advanced * Double(pageCount)).rounded())
            return pages == 1 ? "1 page" : "\(pages) pages"
        }
        return "\(Int((advanced * 100).rounded()))%"
    }

    private func delete(_ session: ReadingSession) {
        Task {
            do {
                if let updated = try await environment.database.deleteReadingSession(
                    bookID: book.id, session: session) {
                    onBookChanged(updated)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Edit one session's start, end, and pages read.
private struct ReadingSessionEditSheet: View {
    let book: Book
    let session: ReadingSession
    let isLatest: Bool
    let onSaved: (Book) -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var startedAt: Date
    @State private var endedAt: Date
    @State private var pages: Int
    @State private var percent: Double
    @State private var saving = false
    @State private var errorMessage: String?

    init(book: Book, session: ReadingSession, isLatest: Bool, onSaved: @escaping (Book) -> Void) {
        self.book = book
        self.session = session
        self.isLatest = isLatest
        self.onSaved = onSaved
        _startedAt = State(initialValue: session.startedAt)
        _endedAt = State(initialValue: session.endedAt)
        let advanced = session.progressAdvanced ?? 0
        if let pageCount = book.pageCount, pageCount > 0 {
            _pages = State(initialValue: Int((advanced * Double(pageCount)).rounded()))
        } else {
            _pages = State(initialValue: 0)
        }
        _percent = State(initialValue: (advanced * 100).rounded())
    }

    private var isValid: Bool { endedAt > startedAt && pages >= 0 && percent >= 0 }

    /// Actual reading time, pauses excluded: the session's segments scale
    /// with the edited span, so duration scales by the same factor. Showing
    /// the raw span would count pause time as reading time.
    private var actualSeconds: Double {
        let oldSpan = session.endedAt.timeIntervalSince(session.startedAt)
        guard oldSpan > 0 else { return max(0, endedAt.timeIntervalSince(startedAt)) }
        return max(0, session.seconds * endedAt.timeIntervalSince(startedAt) / oldSpan)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Started", selection: $startedAt)
                    DatePicker("Ended", selection: $endedAt)
                    LabeledContent("Duration",
                                   value: PhysicalReadingSessionScreen.durationLabel(actualSeconds))
                }
                if let pageCount = book.pageCount, pageCount > 0 {
                    Section {
                        HStack {
                            Text("Pages read")
                            Spacer()
                            TextField("Pages read", value: $pages, format: .number)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 70)
                            Stepper("Pages read", value: $pages, in: 0...pageCount)
                                .labelsHidden()
                        }
                    } footer: {
                        Text(footerText)
                    }
                } else {
                    Section {
                        HStack {
                            Text("Progress")
                            Slider(value: $percent, in: 0...100, step: 1)
                            Text("\(Int(percent))%")
                                .monospacedDigit()
                                .frame(width: 48, alignment: .trailing)
                        }
                    } footer: {
                        Text(footerText)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(AppPalette.error)
                    }
                }
            }
            .navigationTitle("Edit Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || !isValid)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var footerText: String {
        isLatest
            ? "This is the most recent session, so the book's progress will move to match."
            : "Only your reading stats will change."
    }

    private func save() {
        saving = true
        errorMessage = nil
        let advanced: Double
        if let pageCount = book.pageCount, pageCount > 0 {
            advanced = Double(pages) / Double(pageCount)
        } else {
            advanced = percent / 100
        }
        Task {
            do {
                if let updated = try await environment.database.updateReadingSession(
                    bookID: book.id, session: session,
                    startedAt: startedAt, endedAt: endedAt, progressAdvanced: advanced) {
                    onSaved(updated)
                }
                saving = false
                dismiss()
            } catch {
                saving = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
