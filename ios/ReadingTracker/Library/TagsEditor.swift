import SwiftUI

struct TagsEditor: View {
    let book: Book
    let libraryTags: [String]
    let onSave: (Book) -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var tags: [String]
    @State private var newTag: String = ""
    @State private var saving = false
    @State private var error: String?

    init(book: Book, libraryTags: [String], onSave: @escaping (Book) -> Void) {
        self.book = book
        self.libraryTags = libraryTags
        self.onSave = onSave
        _tags = State(initialValue: book.tags)
    }

    private var normalizedNewTag: String {
        newTag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Tags from other books not already on this book
    private var suggestedTags: [String] {
        libraryTags.filter { !tags.contains($0) }
    }

    // Filtered suggestions matching current input
    private var filteredSuggestions: [String] {
        guard !normalizedNewTag.isEmpty else { return [] }
        return suggestedTags.filter { $0.localizedCaseInsensitiveContains(normalizedNewTag) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(tags, id: \.self) { tag in
                        Text(tag)
                    }
                    .onDelete { tags.remove(atOffsets: $0) }
                } footer: {
                    Text("Tags are seeded from Google Books categories that don't match a known genre.")
                }
                Section("Add Tag") {
                    HStack {
                        TextField("New tag", text: $newTag)
                            .submitLabel(.done)
                            .onSubmit(addTag)
                        Button("Add", action: addTag)
                            .disabled(normalizedNewTag.isEmpty || tags.contains(normalizedNewTag))
                    }
                    ForEach(filteredSuggestions, id: \.self) { tag in
                        Button {
                            addExistingTag(tag)
                            newTag = ""
                        } label: {
                            Text(tag)
                                .foregroundStyle(.primary)
                        }
                    }
                }
                if !suggestedTags.isEmpty {
                    Section("From Your Library") {
                        TagSuggestionChips(tags: suggestedTags, onSelect: addExistingTag)
                            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                    }
                }
                if saving { ProgressView("Saving…") }
                if let error { Text(error).foregroundStyle(AppPalette.error) }
            }
            .scrollContentBackground(.hidden)
            .background(AppPalette.background)
            .navigationTitle("Edit Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(saving)
                }
            }
        }
    }

    private func addTag() {
        let tag = normalizedNewTag
        guard !tag.isEmpty, !tags.contains(tag) else { return }
        tags.append(tag)
        newTag = ""
    }

    private func addExistingTag(_ tag: String) {
        guard !tags.contains(tag) else { return }
        tags.append(tag)
    }

    private func save() {
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                let saved = try await environment.database.saveTags(id: book.id, tags: tags)
                onSave(saved)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct TagSuggestionChips: View {
    let tags: [String]
    let onSelect: (String) -> Void

    var body: some View {
        // Manual flow layout using a wrapping HStack approach
        GeometryReader { geo in
            self.flow(in: geo.size.width)
        }
        .frame(minHeight: chipHeight)
    }

    private let chipHeight: CGFloat = 32
    private let hSpacing: CGFloat = 8
    private let vSpacing: CGFloat = 8

    private func flow(in width: CGFloat) -> some View {
        var rows: [[String]] = [[]]
        var currentRowWidth: CGFloat = 0

        for tag in tags {
            let chipWidth = tagWidth(tag) + hSpacing
            if currentRowWidth + chipWidth > width, !rows[rows.count - 1].isEmpty {
                rows.append([])
                currentRowWidth = 0
            }
            rows[rows.count - 1].append(tag)
            currentRowWidth += chipWidth
        }

        return VStack(alignment: .leading, spacing: vSpacing) {
            ForEach(rows.indices, id: \.self) { rowIndex in
                HStack(spacing: hSpacing) {
                    ForEach(rows[rowIndex], id: \.self) { tag in
                        Button {
                            onSelect(tag)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus")
                                    .font(.caption2.weight(.semibold))
                                Text(tag)
                                    .font(.subheadline)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(AppPalette.secondarySurface, in: Capsule())
                            .overlay(Capsule().strokeBorder(AppPalette.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func tagWidth(_ tag: String) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let textWidth = (tag as NSString).size(withAttributes: [.font: font]).width
        return textWidth + 20 + 16 + 4 // icon + padding + gap
    }
}
