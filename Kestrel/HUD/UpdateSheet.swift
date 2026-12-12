import SwiftUI

extension View {
    func updateInstallSheet(isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) { UpdateSheet() }
    }
}

struct UpdateSheet: View {
    @EnvironmentObject private var updater: UpdateChecker

    var body: some View {
        UpdateSheetContent(installer: updater.installer, update: updater.updateAvailable)
    }
}

private struct UpdateSheetContent: View {
    @ObservedObject var installer: UpdateInstaller
    let update: UpdateInfo?
    @State private var confirmRestart = false
    @State private var showManualSteps = false
    @State private var copiedDetails = false

    private var label: String {
        guard let update else { return "the latest version" }
        return update.version ?? "build \(update.build)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Update Kestrel")
                .font(.title3.weight(.semibold))
            if let update {
                Text("\(label) (build \(update.build))")
                    .foregroundColor(.secondary)
                if let notes = update.notes, !notes.isEmpty {
                    Text(notes).font(.footnote).foregroundColor(.secondary)
                }
            }
            if installer.support.isAvailable, !showManualSteps {
                controls
            } else {
                ManualUpdateSteps(reason: manualReason)
            }
        }
        .padding(24)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(installer.isBusy)
        .confirmationDialog("Restart Kestrel?", isPresented: $confirmRestart, titleVisibility: .visible) {
            Button("Restart now") { installer.restart() }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Kestrel closes and reopens on the new version. Your settings and data stay.")
        }
    }

    private var manualReason: String? {
        if case .unavailable(let reason) = installer.support { return reason }
        return nil
    }

    @ViewBuilder
    private var controls: some View {
        switch installer.phase {
        case .idle:
            updateButton
            manualLink
        case .downloaded:
            Text("The update is already downloaded.").font(.footnote).foregroundColor(.secondary)
            updateButton
            manualLink
        case .downloading(let received, let total):
            downloadProgress(received: received, total: total)
        case .installing(let step, let fraction):
            VStack(alignment: .leading, spacing: 8) {
                Text("Installing… \(step)")
                ProgressView(value: fraction)
            }
        case .staged:
            Text("The new version is ready.").foregroundColor(.secondary)
            Button { confirmRestart = true } label: {
                Label("Restart Kestrel", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        case .restarting:
            HStack(spacing: 12) {
                ProgressView()
                Text("Restarting…")
            }
        case .updated:
            Text("Updated. Close Kestrel, then open it from LiveContainer.").foregroundColor(.secondary)
            Button { installer.openLauncher() } label: {
                Label("Open LiveContainer", systemImage: "arrow.up.right.square").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        case .failed(let message):
            Text(message).font(.footnote).foregroundColor(.red)
            Button {
                UIPasteboard.general.string = installer.diagnostics
                copiedDetails = true
            } label: {
                Label(copiedDetails ? "Copied" : "Copy details", systemImage: copiedDetails ? "checkmark" : "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            updateButton
            manualLink
        }
    }

    private var updateButton: some View {
        Button { installer.start() } label: {
            Label("Update to \(label)", systemImage: "arrow.down.circle").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }

    private var manualLink: some View {
        Button("Install manually instead") { showManualSteps = true }
            .font(.footnote)
    }

    private func downloadProgress(received: Int64, total: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if total > 0 {
                ProgressView(value: Double(received), total: Double(total))
                Text("Downloading \(megabytes(received)) of \(megabytes(total))")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            } else {
                ProgressView()
                Text("Downloading…").font(.footnote).foregroundColor(.secondary)
            }
            Button("Cancel", role: .cancel) { installer.cancelDownload() }
        }
    }

    private func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct ManualUpdateSteps: View {
    let reason: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let reason {
                Text("Updating in place is not available: \(reason)")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Text("Close LiveContainer from the app switcher, then open the install link in Safari.")
                .foregroundColor(.secondary)
            Button {
                UIPasteboard.general.string = UpdateChecker.installURL.absoluteString
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy install link", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button {
                UIApplication.shared.open(UpdateChecker.ipaURL)
            } label: {
                Label("Open in Safari", systemImage: "safari")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button {
                UIPasteboard.general.string = UpdateChecker.ipaURL.absoluteString
                UIApplication.shared.open(UpdateChecker.launcherURL)
            } label: {
                Text("Switch to LiveContainer instead")
                    .frame(maxWidth: .infinity)
            }
            Text("There, tap + and paste the copied link.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }
}
