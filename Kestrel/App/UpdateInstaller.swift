import Foundation
import Observation
import UIKit

enum UpdateSupport: Equatable {
    case available
    case unavailable(String)

    var isAvailable: Bool { self == .available }

    static func detect() -> UpdateSupport {
        do {
            _ = try LiveContainerHost.installedBundle()
            return .available
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }
}

@MainActor
@Observable
final class UpdateInstaller {
    enum Phase: Equatable {
        case idle
        case downloading(received: Int64, total: Int64)
        case downloaded
        case installing(step: String, fraction: Double)
        case staged
        case restarting
        case updated
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var diagnostics = ""

    let support: UpdateSupport

    @ObservationIgnored private var update: UpdateInfo?
    @ObservationIgnored private var download: UpdateDownload?
    @ObservationIgnored private var staged: StagedUpdate?
    @ObservationIgnored private var continuesToInstall = false

    var isBusy: Bool {
        switch phase {
        case .installing, .restarting: return true
        default: return false
        }
    }

    init() {
        support = UpdateSupport.detect()
        if support.isAvailable {
            let build = BuildInfo.build
            Task.detached(priority: .utility) { UpdateStorage.removeLeftovers(currentBuild: build) }
        }
    }

    func offer(_ update: UpdateInfo) {
        guard support.isAvailable else { return }
        self.update = update
        guard phase == .idle else { return }
        if UpdateStorage.hasDownload(for: update) {
            phase = .downloaded
        } else if Settings.autoDownloadUpdates {
            startDownload(automatic: true)
        }
    }

    func start() {
        guard let update, support.isAvailable else { return }
        continuesToInstall = true
        switch phase {
        case .downloaded:
            stage()
        case .idle, .failed:
            if UpdateStorage.hasDownload(for: update) {
                stage()
            } else {
                startDownload(automatic: false)
            }
        default:
            break
        }
    }

    func cancelDownload() {
        guard case .downloading = phase else { return }
        continuesToInstall = false
        download?.cancel()
        download = nil
        phase = .idle
    }

    func restart() {
        guard phase == .staged, let staged else { return }
        phase = .restarting
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let installed = try UpdatePackage.swap(staged)
                await self?.relaunch(installed)
            } catch {
                await self?.fail(error, log: staged.log)
            }
        }
    }

    func openLauncher() {
        UIApplication.shared.open(LiveContainerHost.launcherURL)
    }

    private func startDownload(automatic: Bool) {
        guard let update else { return }
        do {
            try UpdateStorage.requireFreeSpace(at: UpdateStorage.directory.deletingLastPathComponent())
        } catch {
            if !automatic { fail(error) }
            return
        }
        phase = .downloading(received: 0, total: update.size ?? 0)
        let build = update.build
        let download = UpdateDownload(
            url: UpdateChecker.ipaURL,
            destination: UpdateStorage.ipaURL(build: build),
            resumeFile: UpdateStorage.resumeURL(build: build),
            allowsExpensiveNetwork: !(automatic && Settings.updatesWifiOnly),
            onProgress: { [weak self] received, total in
                Task { @MainActor in self?.downloadProgress(received: received, total: total) }
            },
            onFinish: { [weak self] result in
                Task { @MainActor in self?.downloadFinished(result, automatic: automatic) }
            }
        )
        self.download = download
        download.start()
    }

    private func downloadProgress(received: Int64, total: Int64) {
        guard case .downloading = phase else { return }
        phase = .downloading(received: received, total: total)
    }

    private func downloadFinished(_ result: Result<URL, Error>, automatic: Bool) {
        guard case .downloading = phase else { return }
        download = nil
        switch result {
        case .success:
            phase = .downloaded
            if continuesToInstall { stage() }
        case .failure(let error):
            continuesToInstall = false
            if automatic {
                phase = .idle
            } else {
                fail(error)
            }
        }
    }

    private func stage() {
        guard let update else { return }
        continuesToInstall = false
        phase = .installing(step: "Preparing", fraction: 0)
        let ipa = UpdateStorage.ipaURL(build: update.build)
        let log = UpdateLog()
        log.add("Running build \(BuildInfo.build), version \(BuildInfo.version), commit \(BuildInfo.commit)")
        diagnostics = ""
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let staged = try UpdatePackage.stage(update: update, ipa: ipa, log: log) { step, fraction in
                    Task { @MainActor in self?.installProgress(step: step, fraction: fraction) }
                }
                await self?.finishStaging(staged)
            } catch {
                await self?.fail(error, log: log)
            }
        }
    }

    private func installProgress(step: String, fraction: Double) {
        guard case .installing = phase else { return }
        phase = .installing(step: step, fraction: fraction)
    }

    private func finishStaging(_ staged: StagedUpdate) {
        self.staged = staged
        phase = .staged
    }

    private func relaunch(_ installed: URL) {
        UpdateStorage.discardDownload(build: staged?.build ?? 0)
        staged = nil
        LiveContainerHost.relaunch(opening: installed.lastPathComponent) { [weak self] _ in
            self?.phase = .updated
        }
    }

    private func fail(_ error: Error, log: UpdateLog? = nil) {
        continuesToInstall = false
        staged = nil
        let lines = [log?.text, "Error: \(error.localizedDescription)"].compactMap { $0 }
        diagnostics = lines.joined(separator: "\n")
        phase = .failed(error.localizedDescription)
    }
}
