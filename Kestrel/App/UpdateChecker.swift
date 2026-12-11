import SwiftUI
import UIKit

enum BuildInfo {
    static var build: Int { Int(string("CFBundleVersion")) ?? 0 }
    static var version: String { string("CFBundleShortVersionString") }
    static var commit: String { string("KestrelCommit") }
    static var shortCommit: String {
        let value = commit
        return value.isEmpty || value.hasPrefix("$(") ? "dev" : String(value.prefix(7))
    }

    private static func string(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }
}

struct UpdateInfo: Decodable, Equatable {
    let version: String?
    let build: Int
    let commit: String
    let notes: String?
}

@MainActor
final class UpdateChecker: ObservableObject {
    static let versionURL = URL(string: "https://github.com/aryanwf/kestrel/releases/download/latest/version.json")!
    static let ipaURL = URL(string: "https://github.com/aryanwf/kestrel/releases/download/latest/Kestrel.ipa")!
    static let installURL = URL(string: "livecontainer://install?url=https%3A%2F%2Fgithub.com%2Faryanwf%2Fkestrel%2Freleases%2Fdownload%2Flatest%2FKestrel.ipa")!
    static let launcherURL = URL(string: "livecontainer://livecontainer-launch?bundle-name=ui")!
    static let minInterval: TimeInterval = 30 * 60

    @Published private(set) var updateAvailable: UpdateInfo?
    @Published private(set) var checking = false
    @Published private(set) var checkedOnce = false

    private var lastCheck: Date?

    func checkIfDue() {
        guard Settings.autoUpdateCheck else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.minInterval { return }
        Task { await check() }
    }

    func check() async {
        guard !checking else { return }
        checking = true
        lastCheck = Date()
        defer {
            checking = false
            checkedOnce = true
        }
        var request = URLRequest(url: Self.versionURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("\(Int(Date().timeIntervalSince1970))", forHTTPHeaderField: "X-Cache-Bust")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let info = try? JSONDecoder().decode(UpdateInfo.self, from: data) else { return }
        let newer = info.build > BuildInfo.build
        updateAvailable = newer ? info : nil
    }

    static var runsInsideLiveContainer: Bool { getenv("LC_HOME_PATH") != nil }

    func install(showSheet: () -> Void) {
        if Self.runsInsideLiveContainer {
            showSheet()
            return
        }
        let app = UIApplication.shared
        if app.canOpenURL(Self.installURL) {
            app.open(Self.installURL) { opened in
                if !opened { app.open(Self.ipaURL) }
            }
        } else {
            app.open(Self.ipaURL)
        }
    }
}

struct UpdateBanner: View {
    @EnvironmentObject var updater: UpdateChecker
    @State private var showInstallSheet = false
    @AppStorage(SettingsKey.showUpdateBanner) private var showBanner = true
    @AppStorage(SettingsKey.dismissedUpdateBuild) private var dismissedBuild = 0

    var body: some View {
        if showBanner, let update = updater.updateAvailable, dismissedBuild < update.build {
            HStack(spacing: 4) {
                Button(action: { updater.install { showInstallSheet = true } }) {
                    Text(update.version.map { "Update available · \($0) · Tap to install" } ?? "Update available · Tap to install")
                        .font(HUDStyle.font(13, .medium))
                        .foregroundColor(HUDStyle.fg)
                        .padding(.leading, 12)
                        .padding(.vertical, 7)
                }
                Button(action: { dismissedBuild = update.build }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(HUDStyle.fgDim)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                }
                .accessibilityLabel("Dismiss")
            }
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
            .transition(.opacity.combined(with: .move(edge: .top)))
            .updateInstallSheet(isPresented: $showInstallSheet)
        }
    }
}

struct UpdateInstallSheet: View {
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Update Kestrel")
                .font(.title3.weight(.semibold))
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
        .padding(24)
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium])
    }
}

extension View {
    func updateInstallSheet(isPresented: Binding<Bool>) -> some View {
        sheet(isPresented: isPresented) { UpdateInstallSheet() }
    }
}
