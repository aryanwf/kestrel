import CryptoKit
import Foundation
import ZIPFoundation

enum UpdateFailure: LocalizedError {
    case notInLiveContainer
    case unsupportedLayout
    case notWritable
    case lowDisk(freeBytes: Int64)
    case downloadRejected(Int)
    case checksumMismatch
    case badArchive
    case wrongApp(String)
    case wrongVersion(String)
    case missingSettings
    case swapFailed(String)

    var errorDescription: String? {
        switch self {
        case .notInLiveContainer:
            return "Kestrel is not running inside LiveContainer."
        case .unsupportedLayout:
            return "This copy of Kestrel is not stored where LiveContainer keeps its apps."
        case .notWritable:
            return "Kestrel cannot write to its LiveContainer app folder."
        case .lowDisk(let freeBytes):
            let free = ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file)
            let needed = ByteCountFormatter.string(fromByteCount: UpdateStorage.minimumFreeBytes, countStyle: .file)
            return "Not enough free space: \(free) free, about \(needed) needed."
        case .downloadRejected(let status):
            return "The download server answered with status \(status)."
        case .checksumMismatch:
            return "The download is damaged (checksum does not match). Try again."
        case .badArchive:
            return "The download is not a valid Kestrel app."
        case .wrongApp(let identifier):
            return "The download is for a different app (\(identifier))."
        case .wrongVersion(let found):
            return "The download is a different version than expected (\(found)). Check for updates and try again."
        case .missingSettings:
            return "Could not read the LiveContainer settings of this app."
        case .swapFailed(let reason):
            return "Could not swap in the new version: \(reason). The old version was kept."
        }
    }
}

struct StagedUpdate {
    let root: URL
    let bundle: URL
    let build: Int
}

enum UpdateStorage {
    static let minimumFreeBytes: Int64 = 1_200_000_000
    static let stagingPrefix = "KestrelUpdate-"
    static let backupExtension = "backup"
    static let targetBundleIdentifier = "com.aryanwf.kestrel"

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KestrelUpdate", isDirectory: true)
    }

    static func ipaURL(build: Int) -> URL {
        directory.appendingPathComponent("Kestrel-\(build).ipa")
    }

    static func resumeURL(build: Int) -> URL {
        directory.appendingPathComponent("Kestrel-\(build).resume")
    }

    static func hasDownload(for update: UpdateInfo) -> Bool {
        let path = ipaURL(build: update.build).path
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64, size > 0 else { return false }
        return update.size.map { $0 == size } ?? true
    }

    static func discardDownload(build: Int) {
        try? FileManager.default.removeItem(at: ipaURL(build: build))
        try? FileManager.default.removeItem(at: resumeURL(build: build))
    }

    static func freeBytes(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    static func requireFreeSpace(at url: URL) throws {
        if let free = freeBytes(at: url), free < minimumFreeBytes {
            throw UpdateFailure.lowDisk(freeBytes: free)
        }
    }

    static func removeLeftovers(currentBuild: Int) {
        let fileManager = FileManager.default
        let prefix = "Kestrel-"
        let downloads = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for item in downloads {
            let name = item.deletingPathExtension().lastPathComponent
            let build = name.hasPrefix(prefix) ? Int(name.dropFirst(prefix.count)) : nil
            if build.map({ $0 <= currentBuild }) ?? true {
                try? fileManager.removeItem(at: item)
            }
        }
        guard let applications = try? LiveContainerHost.installedBundle().deletingLastPathComponent() else { return }
        let items = (try? fileManager.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent.hasPrefix(stagingPrefix) {
            try? fileManager.removeItem(at: item)
        }
    }
}

enum UpdatePackage {
    typealias Report = (String, Double) -> Void

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 4 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func stage(update: UpdateInfo, ipa: URL, report: @escaping Report) throws -> StagedUpdate {
        let fileManager = FileManager.default
        let installed = try LiveContainerHost.installedBundle()
        let applications = installed.deletingLastPathComponent()
        try UpdateStorage.requireFreeSpace(at: applications)

        if let expected = update.sha256?.lowercased(), !expected.isEmpty {
            report("Verifying download", 0)
            guard try sha256(of: ipa) == expected else {
                UpdateStorage.discardDownload(build: update.build)
                throw UpdateFailure.checksumMismatch
            }
        }

        let root = applications.appendingPathComponent("\(UpdateStorage.stagingPrefix)\(update.build)", isDirectory: true)
        try? fileManager.removeItem(at: root)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

        do {
            try unpack(ipa, into: root, report: report)
            let bundle = try findBundle(in: root)
            report("Checking the new version", 1)
            try verify(bundle: bundle, against: update)
            report("Keeping your settings", 1)
            try carryOverSettings(from: installed, to: bundle)
            return StagedUpdate(root: root, bundle: bundle, build: update.build)
        } catch {
            try? fileManager.removeItem(at: root)
            if case UpdateFailure.badArchive = error {
                UpdateStorage.discardDownload(build: update.build)
            }
            throw error
        }
    }

    static func swap(_ staged: StagedUpdate) throws -> URL {
        let fileManager = FileManager.default
        let installed = try LiveContainerHost.installedBundle()
        let backup = installed.appendingPathExtension(UpdateStorage.backupExtension)
        try? fileManager.removeItem(at: backup)
        do {
            try fileManager.moveItem(at: installed, to: backup)
        } catch {
            throw UpdateFailure.swapFailed(error.localizedDescription)
        }
        do {
            try fileManager.moveItem(at: staged.bundle, to: installed)
            guard bundleBuild(at: installed) == String(staged.build) else { throw UpdateFailure.badArchive }
        } catch {
            try? fileManager.removeItem(at: installed)
            try? fileManager.moveItem(at: backup, to: installed)
            throw UpdateFailure.swapFailed(error.localizedDescription)
        }
        try? fileManager.removeItem(at: staged.root)
        return installed
    }

    private static func unpack(_ ipa: URL, into root: URL, report: @escaping Report) throws {
        let progress = Progress()
        var lastReported = -1.0
        let observation = progress.observe(\.fractionCompleted) { progress, _ in
            let fraction = progress.fractionCompleted
            guard fraction - lastReported >= 0.01 else { return }
            lastReported = fraction
            report("Unpacking", fraction)
        }
        defer { observation.invalidate() }
        report("Unpacking", 0)
        do {
            try FileManager.default.unzipItem(at: ipa, to: root, progress: progress)
        } catch {
            throw UpdateFailure.badArchive
        }
    }

    private static func findBundle(in root: URL) throws -> URL {
        let payload = root.appendingPathComponent("Payload", isDirectory: true)
        let apps = ((try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let bundle = apps.first else { throw UpdateFailure.badArchive }
        return bundle
    }

    private static func verify(bundle: URL, against update: UpdateInfo) throws {
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) as? [String: Any] else {
            throw UpdateFailure.badArchive
        }
        let identifier = info["CFBundleIdentifier"] as? String ?? "unknown"
        guard identifier == UpdateStorage.targetBundleIdentifier else { throw UpdateFailure.wrongApp(identifier) }
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        guard build == String(update.build) else { throw UpdateFailure.wrongVersion("build \(build)") }
        if let version = update.version, let found = info["CFBundleShortVersionString"] as? String, found != version {
            throw UpdateFailure.wrongVersion(found)
        }
        if let commit = info["KestrelCommit"] as? String, !commit.isEmpty, !update.commit.isEmpty, commit != update.commit {
            throw UpdateFailure.wrongVersion("commit \(commit.prefix(7))")
        }
        guard let executable = info["CFBundleExecutable"] as? String,
              FileManager.default.isExecutableFile(atPath: bundle.appendingPathComponent(executable).path) else {
            throw UpdateFailure.badArchive
        }
    }

    private static func carryOverSettings(from installed: URL, to bundle: URL) throws {
        let name = LiveContainerHost.appInfoFileName
        guard let data = try? Data(contentsOf: installed.appendingPathComponent(name)),
              var info = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw UpdateFailure.missingSettings
        }
        if info["LCTweakLoaderCantInject"] as? Bool == true {
            info.removeValue(forKey: "dontInjectTweakLoader")
        }
        for key in ["LCClassicModeCache", "segCountMismatch", "LCTweakLoaderCantInject"] {
            info.removeValue(forKey: key)
        }
        info["LCPatchRevision"] = -1
        info["installationDate"] = Date()
        let output = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try output.write(to: bundle.appendingPathComponent(name), options: .atomic)
    }

    private static func bundleBuild(at bundle: URL) -> String? {
        (NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) as? [String: Any])?["CFBundleVersion"] as? String
    }
}
