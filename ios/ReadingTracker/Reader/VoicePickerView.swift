import SwiftUI

/// Reusable voice list for voice reading. The caller provides the
/// surrounding `Section`; each voice is one row. Tapping a row selects
/// it; tapping the play button previews it without selecting.
struct VoicePickerView: View {
    let selectedVoiceID: String
    let onSelect: (String) -> Void
    @ObservedObject private var controller = VoiceReadController.shared

    var body: some View {
        ForEach(VoiceReadController.voices) { voice in
            HStack(spacing: 12) {
                Button {
                    onSelect(voice.id)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(voice.name)
                                .foregroundStyle(AppPalette.text)
                            Text(voice.detail)
                                .font(.subheadline)
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                        Spacer()
                        if selectedVoiceID == voice.id {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(AppPalette.accent)
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voice.name)
                .accessibilityAddTraits(selectedVoiceID == voice.id ? .isSelected : [])

                Button {
                    Task { await controller.preview(voiceID: voice.id) }
                } label: {
                    Group {
                        if controller.previewingVoiceID == voice.id {
                            ProgressView()
                        } else {
                            Image(systemName: "play.circle")
                                .font(.title3)
                                .foregroundStyle(AppPalette.accent)
                        }
                    }
                    .frame(width: 32, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(controller.previewingVoiceID != nil && controller.previewingVoiceID != voice.id)
                .accessibilityLabel("Preview \(voice.name)")
            }
        }

        if let previewFailure = controller.previewFailure {
            Text(previewFailure)
                .font(.footnote)
                .foregroundStyle(AppPalette.error)
        }
    }
}
