import SwiftUI

/// Settings section for iCloud backup: status, auto-backup toggle, manual
/// backup, restore (newest or an older retained backup), safety-copy revert,
/// and deleting the iCloud backup.
struct ICloudBackupSettingsSection: View {
    @ObservedObject var backup: ICloudBackupManager

    @State private var restoreCandidate: ICloudBackupManifest?
    @State private var confirmingOverwrite = false
    @State private var confirmingDelete = false
    @State private var confirmingRevert = false
    @State private var showingOlderBackups = false

    var body: some View {
        Section("iCloud Backup") {
            statusRow

            Toggle(isOn: Binding(
                get: { backup.autoBackupEnabled },
                set: { backup.setAutoBackupEnabled($0) })) {
                Label("Back Up Automatically", systemImage: "arrow.triangle.2.circlepath.icloud")
            }
            .disabled(backup.isWorking)

            if backup.hasNewerRemoteBackup, let newest = backup.newestManifest {
                Text("A newer backup from \(newest.deviceName) exists. Restore it below, "
                     + "or back up anyway to replace it with this device's library.")
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            }

            Button {
                if backup.hasNewerRemoteBackup {
                    confirmingOverwrite = true
                } else {
                    Task { await backup.backUpNow(force: false) }
                }
            } label: {
                Label("Back Up Now", systemImage: "icloud.and.arrow.up")
            }
            .disabled(backup.isWorking || backup.availability == .signedOut
                      || backup.availability == .containerUnavailable)

            if let newest = backup.newestManifest {
                restoreRow(newest, title: "Restore from iCloud")
            }

            if backup.manifests.count > 1 {
                DisclosureGroup(isExpanded: $showingOlderBackups) {
                    ForEach(Array(backup.manifests.dropFirst())) { manifest in
                        restoreRow(manifest, title: "Restore Older Backup")
                    }
                } label: {
                    Label("Older Backups", systemImage: "clock")
                }
            }

            if let safetyDate = backup.safetyCopyDate {
                Button {
                    confirmingRevert = true
                } label: {
                    rowLabel("Library Before Restore",
                             systemImage: "clock.arrow.circlepath",
                             subtitle: Self.dateText(safetyDate))
                }
                .disabled(backup.isWorking)
            }

            if !backup.manifests.isEmpty {
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete iCloud Backup", systemImage: "trash")
                        .foregroundStyle(.red)
                }
                .disabled(backup.isWorking)
            }

            if let errorMessage = backup.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .listRowBackground(AppPalette.surface)
        .task {
            await backup.refresh()
        }
        .confirmationDialog(
            "Restore this backup?",
            isPresented: Binding(
                get: { restoreCandidate != nil },
                set: { if !$0 { restoreCandidate = nil } }),
            titleVisibility: .visible) {
            Button("Restore", role: .destructive) {
                if let manifest = restoreCandidate {
                    restoreCandidate = nil
                    Task { await backup.restore(manifest) }
                }
            }
            Button("Cancel", role: .cancel) { restoreCandidate = nil }
        } message: {
            if let manifest = restoreCandidate {
                Text("This replaces the library on this device with the backup from "
                     + "\(Self.dateText(manifest.createdAt)) (\(manifest.deviceName), "
                     + "\(manifest.bookCount) books), including changes that have not "
                     + "been backed up yet. Your current library is kept on this device "
                     + "so you can go back to it. Hardcover will need to be reconnected "
                     + "and the voice model downloaded again.")
            }
        }
        .confirmationDialog(
            "Replace the newer backup?",
            isPresented: $confirmingOverwrite,
            titleVisibility: .visible) {
            Button("Back Up Anyway", role: .destructive) {
                Task { await backup.backUpNow(force: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let newest = backup.newestManifest {
                Text("The backup in iCloud is from \(newest.deviceName) "
                     + "(\(Self.dateText(newest.createdAt))). Backing up now makes this "
                     + "device's library the newest backup.")
            }
        }
        .confirmationDialog(
            "Delete the iCloud backup?",
            isPresented: $confirmingDelete,
            titleVisibility: .visible) {
            Button("Delete Backup", role: .destructive) {
                Task { await backup.deleteICloudBackup() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every backup of your library from iCloud. "
                 + "The library on this device is not changed.")
        }
        .confirmationDialog(
            "Go back to your previous library?",
            isPresented: $confirmingRevert,
            titleVisibility: .visible) {
            Button("Go Back", role: .destructive) {
                Task { await backup.revertToSafetyCopy() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the library on this device with the one from before "
                 + "the last restore. The current library is kept so you can switch back.")
        }
    }

    /// Title with its subtitle underneath, full row width; no split-half rows.
    private func rowLabel(_ title: String, systemImage: String,
                          subtitle: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppPalette.secondaryText)
            }
        } icon: {
            Image(systemName: systemImage)
        }
    }

    private func restoreRow(_ manifest: ICloudBackupManifest,
                            title: String) -> some View {
        Button {
            restoreCandidate = manifest
        } label: {
            rowLabel(title, systemImage: "icloud.and.arrow.down",
                     subtitle: Self.summary(of: manifest))
        }
        .disabled(backup.isWorking)
    }

    @ViewBuilder
    private var statusRow: some View {
        if backup.isWorking {
            HStack(spacing: 10) {
                ProgressView()
                VStack(alignment: .leading, spacing: 4) {
                    Text(backup.workingLabel.isEmpty ? "Working…" : backup.workingLabel)
                        .foregroundStyle(AppPalette.secondaryText)
                    if let progress = backup.progress {
                        ProgressView(value: progress)
                    }
                }
            }
        } else {
            switch backup.availability {
            case .unknown:
                Text("Checking iCloud…")
                    .foregroundStyle(AppPalette.secondaryText)
            case .signedOut:
                Text("Sign in to iCloud on this device to back up your library.")
                    .foregroundStyle(AppPalette.secondaryText)
            case .containerUnavailable:
                Text("iCloud is signed in, but the app's iCloud container is not "
                     + "available yet. Check that iCloud Drive is on.")
                    .foregroundStyle(AppPalette.secondaryText)
            case .available:
                if let newest = backup.newestManifest {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Last Backup")
                        Text("\(Self.dateText(newest.createdAt)) · "
                             + "\(Self.sizeText(newest.totalBytes)) · \(newest.deviceName)")
                            .font(.caption)
                            .foregroundStyle(AppPalette.secondaryText)
                        if !newest.missingFileNames.isEmpty {
                            Text("\(newest.missingFileNames.count) book file(s) were missing "
                                 + "on the device that made this backup and are not in it.")
                                .font(.caption)
                                .foregroundStyle(AppPalette.secondaryText)
                        }
                    }
                } else {
                    Text("No backup yet. Back up to keep your library safe if you switch devices.")
                        .foregroundStyle(AppPalette.secondaryText)
                }
            }
        }
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func summary(of manifest: ICloudBackupManifest) -> String {
        "\(dateText(manifest.createdAt)) · \(manifest.bookCount) books"
    }
}
