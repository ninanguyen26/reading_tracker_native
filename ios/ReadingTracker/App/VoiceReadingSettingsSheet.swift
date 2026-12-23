import SwiftUI

/// Settings > Voice Reading: default voice, playback speed and the
/// on-device voice model.
struct VoiceReadingSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controller = VoiceReadController.shared
    @AppStorage(VoiceReadController.defaultVoiceStorageKey) private var defaultVoiceID = "af_heart"
    @State private var showingDeleteConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VoicePickerView(selectedVoiceID: defaultVoiceID) { voiceID in
                        // Default only: changing it here does not disturb
                        // a book that is already playing or paused.
                        defaultVoiceID = voiceID
                    }
                } header: {
                    Text("Default Voice")
                } footer: {
                    Text("This voice is used for books you start listening to. You can pick a different voice for a book in the reader.")
                }
                .listRowBackground(AppPalette.surface)

                Section {
                    Picker("Speed", selection: Binding(
                        get: { controller.speed },
                        set: { controller.setSpeed($0) }
                    )) {
                        ForEach(VoiceReadController.speedSteps, id: \.self) { speed in
                            Text(Self.speedLabel(speed)).tag(speed)
                        }
                    }
                } header: {
                    Text("Speed")
                } footer: {
                    Text("Applies everywhere, including while you are listening.")
                }
                .listRowBackground(AppPalette.surface)

                Section {
                    LabeledContent(
                        "Voice model",
                        value: controller.isModelDownloaded
                            ? "Downloaded (\(VoiceReadController.modelDownloadSizeMB) MB)"
                            : "Not downloaded (\(VoiceReadController.modelDownloadSizeMB) MB)"
                    )

                    if controller.isModelDownloaded {
                        Button(role: .destructive) {
                            showingDeleteConfirmation = true
                        } label: {
                            Label("Delete Voice Model", systemImage: "trash")
                        }
                    } else {
                        Button {
                            Task { await controller.downloadModel() }
                        } label: {
                            if controller.state == .downloading {
                                HStack(spacing: 8) {
                                    ProgressView()
                                    Text("Downloading…")
                                }
                            } else {
                                Label("Download Voice Model", systemImage: "arrow.down.circle")
                            }
                        }
                        .disabled(controller.state == .downloading)
                    }
                } header: {
                    Text("Voice Model")
                } footer: {
                    Text("The voice model is stored on this device, so voice reading works offline.")
                }
                .listRowBackground(AppPalette.surface)
            }
            .scrollContentBackground(.hidden)
            .background(AppPalette.background)
            .foregroundStyle(AppPalette.text)
            .toolbarBackground(AppPalette.surface, for: .navigationBar)
            .navigationTitle("Voice Reading")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog(
                "Delete voice model?",
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete Model", role: .destructive) {
                    Task { await controller.deleteModel() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Voice reading will need to download the \(VoiceReadController.modelDownloadSizeMB) MB model again before it can be used.")
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Trimmed multiplier: 0.75×, 1×, 1.25×, 1.5×, …
    private static func speedLabel(_ speed: Double) -> String {
        speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}
