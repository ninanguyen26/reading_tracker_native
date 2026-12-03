import SwiftUI

struct TagsEditor: View {
    let book: Book
    let onSave: (Book) -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var tags: [String]
    @State private var newTag: String = ""
    @State private var saving = false
    @State private var error: String?

    init(book: Book, onSave: @escaping (Book) -> Void) {
        self.book = book
        self.onSave = onSave
        _tags = State(initialValue: book.tags)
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

    private var normalizedNewTag: String {
        newTag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func addTag() {
        let tag = normalizedNewTag
        guard !tag.isEmpty, !tags.contains(tag) else { return }
        tags.append(tag)
        newTag = ""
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
