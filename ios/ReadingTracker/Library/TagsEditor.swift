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

    private var suggestedTags: [String] {
        libraryTags.filter { !tags.contains($0) }
    }

    private var filteredSuggestions: [String] {
        guard !normalizedNewTag.isEmpty else { return [] }
        return suggestedTags.filter { $0.localizedCaseInsensitiveContains(normalizedNewTag) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Current tags
                    VStack(alignment: .leading, spacing: 10) {
                        TagSectionLabel("Current Tags")
                        if tags.isEmpty {
                            Text("No tags yet")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            RemovableTagChips(tags: tags) { tag in
                                withAnimation(.spring(duration: 0.2)) {
                                    tags.removeAll { $0 == tag }
                                }
                            }
                        }
                    }

                    // Add tag field + type-ahead suggestions
                    VStack(alignment: .leading, spacing: 10) {
                        TagSectionLabel("Add Tag")
                        HStack(spacing: 8) {
                            TextField("Search or add new tag", text: $newTag)
                                .submitLabel(.done)
                                .onSubmit(addTag)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                            if !normalizedNewTag.isEmpty && !tags.contains(normalizedNewTag) {
                                Button("Add", action: addTag)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AppPalette.onAccent)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(AppPalette.accent, in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                        .animation(.easeInOut(duration: 0.15), value: normalizedNewTag.isEmpty)

                        if !filteredSuggestions.isEmpty {
                            TagSuggestionChips(tags: filteredSuggestions) { tag in
                                addExistingTag(tag)
                                newTag = ""
                            }
                        }
                    }

                    if saving { ProgressView("Saving…").frame(maxWidth: .infinity) }
                    if let error { Text(error).foregroundStyle(AppPalette.error) }
                }
                .padding(16)
            }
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
        withAnimation(.spring(duration: 0.2)) { tags.append(tag) }
        newTag = ""
    }

    private func addExistingTag(_ tag: String) {
        guard !tags.contains(tag) else { return }
        withAnimation(.spring(duration: 0.2)) { tags.append(tag) }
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

// MARK: - Section Label

private struct TagSectionLabel: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.3)
    }
}

// MARK: - Removable Chips (current tags)

private struct RemovableTagChips: View {
    let tags: [String]
    let onRemove: (String) -> Void

    private let hSpacing: CGFloat = 8
    private let vSpacing: CGFloat = 8
    private let chipHeight: CGFloat = 34

    var body: some View {
        GeometryReader { geo in
            flow(in: geo.size.width)
        }
        .frame(minHeight: chipHeight)
    }

    private func flow(in width: CGFloat) -> some View {
        var rows: [[String]] = [[]]
        var currentRowWidth: CGFloat = 0

        for tag in tags {
            let w = chipWidth(tag) + hSpacing
            if currentRowWidth + w > width, !rows[rows.count - 1].isEmpty {
                rows.append([])
                currentRowWidth = 0
            }
            rows[rows.count - 1].append(tag)
            currentRowWidth += w
        }

        let rowCount = rows.count
        return VStack(alignment: .leading, spacing: vSpacing) {
            ForEach(rows.indices, id: \.self) { i in
                HStack(spacing: hSpacing) {
                    ForEach(rows[i], id: \.self) { tag in
                        RemovableChip(tag: tag) { onRemove(tag) }
                    }
                }
            }
        }
        .frame(minHeight: CGFloat(rowCount) * (chipHeight + vSpacing) - vSpacing)
    }

    private func chipWidth(_ tag: String) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let textWidth = (tag as NSString).size(withAttributes: [.font: font]).width
        // leading pad (12) + text + gap (5) + xmark (~12) + trailing pad (8)
        return textWidth + 37
    }
}

private struct RemovableChip: View {
    let tag: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Text(tag)
                .font(.subheadline.weight(.medium))
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(AppPalette.accent.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .padding(.vertical, 7)
        .background(AppPalette.accent.opacity(0.15), in: Capsule())
    }
}

// MARK: - Suggestion Chips (type-ahead results)

private struct TagSuggestionChips: View {
    let tags: [String]
    let onSelect: (String) -> Void

    private let hSpacing: CGFloat = 8
    private let vSpacing: CGFloat = 8
    private let chipHeight: CGFloat = 32

    var body: some View {
        GeometryReader { geo in
            flow(in: geo.size.width)
        }
        .frame(minHeight: chipHeight)
    }

    private func flow(in width: CGFloat) -> some View {
        var rows: [[String]] = [[]]
        var currentRowWidth: CGFloat = 0

        for tag in tags {
            let w = chipWidth(tag) + hSpacing
            if currentRowWidth + w > width, !rows[rows.count - 1].isEmpty {
                rows.append([])
                currentRowWidth = 0
            }
            rows[rows.count - 1].append(tag)
            currentRowWidth += w
        }

        let rowCount = rows.count
        return VStack(alignment: .leading, spacing: vSpacing) {
            ForEach(rows.indices, id: \.self) { i in
                HStack(spacing: hSpacing) {
                    ForEach(rows[i], id: \.self) { tag in
                        Button { onSelect(tag) } label: {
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
        .frame(minHeight: CGFloat(rowCount) * (chipHeight + vSpacing) - vSpacing)
    }

    private func chipWidth(_ tag: String) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let textWidth = (tag as NSString).size(withAttributes: [.font: font]).width
        return textWidth + 20 + 16 + 4
    }
}
