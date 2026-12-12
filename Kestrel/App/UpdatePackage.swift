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
    case unpackFailed(String)
    case missingBundle(String)
    case unreadableInfo(String)
    case bundleIdentifierMismatch(got: String, expected: String)
    case buildMismatch(got: String, expected: String)
    case missingExecutable(String)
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
        case .unpackFailed(let reason):
            return "Could not unpack the download: \(reason)"
        case .missingBundle(let reason):
            return "No app found in the download: \(reason)"
        case .unreadableInfo(let reason):
            return "Could not read Info.plist of the download: \(reason)"
        case .bundleIdentifierMismatch(let got, let expected):
            return "Bundle id mismatch: got \(got), expected \(expected)."
        case .buildMismatch(let got, let expected):
            return "Build mismatch: the download is build \(got), expected \(expected). Check for updates and try again."
        case .missingExecutable(let reason):
            return "The downloaded app has no usable executable: \(reason)"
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
    let log: UpdateLog
}

final class UpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

enum UpdateStorage {
    static let minimumFreeBytes: Int64 = 1_200_000_000
    static let stagingPrefix = "KestrelUpdate-"
    static let backupExtension = "backup"
    static let targetBundleIdentifier = "com.aryanwf.kestrel"
    static let originalBundleIdentifierKey = "LCOrignalBundleIdentifier"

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

    static func stage(update: UpdateInfo, ipa: URL, log: UpdateLog, report: @escaping Report) throws -> StagedUpdate {
        let fileManager = FileManager.default
        let installed = try LiveContainerHost.installedBundle()
        let applications = installed.deletingLastPathComponent()
        try UpdateStorage.requireFreeSpace(at: applications)

        log.add("Installed bundle: \(installed.path)")
        log.add("Update: version \(update.version ?? "nil"), build \(update.build), commit \(update.commit)")
        log.add("Expected sha256: \(update.sha256 ?? "nil"), size: \(update.size.map(String.init) ?? "nil")")
        let ipaSize = (try? fileManager.attributesOfItem(atPath: ipa.path))?[.size] as? Int64
        log.add("IPA: \(ipa.path), size \(ipaSize.map(String.init) ?? "missing")")
        log.add("Free space: \(UpdateStorage.freeBytes(at: applications).map(String.init) ?? "unknown")")

        if let expected = update.sha256?.lowercased(), !expected.isEmpty {
            report("Verifying download", 0)
            let actual = try sha256(of: ipa)
            log.add("Actual sha256: \(actual)")
            guard actual == expected else {
                UpdateStorage.discardDownload(build: update.build)
                throw UpdateFailure.checksumMismatch
            }
        }

        let root = applications.appendingPathComponent("\(UpdateStorage.stagingPrefix)\(update.build)", isDirectory: true)
        log.add("Staging folder: \(root.path)")
        try? fileManager.removeItem(at: root)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

        do {
            try unpack(ipa, into: root, log: log, report: report)
            let bundle = try findBundle(in: root, log: log)
            report("Checking the new version", 1)
            try verify(bundle: bundle, against: update, installed: installed, log: log)
            report("Keeping your settings", 1)
            try carryOverSettings(from: installed, to: bundle)
            log.add("Settings carried over")
            return StagedUpdate(root: root, bundle: bundle, build: update.build, log: log)
        } catch {
            log.add("Failed: \(error)")
            try? fileManager.removeItem(at: root)
            switch error {
            case UpdateFailure.unpackFailed, UpdateFailure.missingBundle, UpdateFailure.unreadableInfo:
                UpdateStorage.discardDownload(build: update.build)
            default:
                break
            }
            throw error
        }
    }

    static func swap(_ staged: StagedUpdate) throws -> URL {
        let fileManager = FileManager.default
        let installed = try LiveContainerHost.installedBundle()
        let backup = installed.appendingPathExtension(UpdateStorage.backupExtension)
        staged.log.add("Swapping \(staged.bundle.path) into \(installed.path)")
        try? fileManager.removeItem(at: backup)
        do {
            try fileManager.moveItem(at: installed, to: backup)
        } catch {
            staged.log.add("Backup failed: \(error)")
            throw UpdateFailure.swapFailed(error.localizedDescription)
        }
        do {
            try fileManager.moveItem(at: staged.bundle, to: installed)
            let found = bundleBuild(at: installed)
            staged.log.add("Build after swap: \(found ?? "unreadable")")
            guard found.flatMap({ Int($0) }) == staged.build else {
                throw UpdateFailure.buildMismatch(got: found ?? "unknown", expected: String(staged.build))
            }
        } catch {
            staged.log.add("Swap failed, restoring backup: \(error)")
            try? fileManager.removeItem(at: installed)
            try? fileManager.moveItem(at: backup, to: installed)
            throw UpdateFailure.swapFailed(error.localizedDescription)
        }
        try? fileManager.removeItem(at: staged.root)
        return installed
    }

    private static func unpack(_ ipa: URL, into root: URL, log: UpdateLog, report: @escaping Report) throws {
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
            log.add("Unpacked")
        } catch {
            log.add("Unpack error: \(error) (\((error as NSError).domain) \((error as NSError).code))")
            throw UpdateFailure.unpackFailed(error.localizedDescription)
        }
    }

    private static func listing(of directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func findBundle(in root: URL, log: UpdateLog) throws -> URL {
        let payload = root.appendingPathComponent("Payload", isDirectory: true)
        log.add("Root contents: \(listing(of: root).map(\.lastPathComponent))")
        let payloadContents = listing(of: payload)
        log.add("Payload contents: \(payloadContents.map(\.lastPathComponent))")
        let apps = payloadContents.filter { $0.pathExtension == "app" }
        guard let bundle = apps.first else {
            throw UpdateFailure.missingBundle("Payload has \(payloadContents.count) items and none is an .app")
        }
        log.add("Using bundle: \(bundle.lastPathComponent) (\(apps.count) found)")
        return bundle
    }

    private static func verify(bundle: URL, against update: UpdateInfo, installed: URL, log: UpdateLog) throws {
        let infoURL = bundle.appendingPathComponent("Info.plist")
        let info: [String: Any]
        do {
            let data = try Data(contentsOf: infoURL)
            log.add("Info.plist: \(data.count) bytes")
            guard let parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
                throw UpdateFailure.unreadableInfo("not a dictionary")
            }
            info = parsed
        } catch let failure as UpdateFailure {
            throw failure
        } catch {
            throw UpdateFailure.unreadableInfo(error.localizedDescription)
        }

        let identifier = info["CFBundleIdentifier"] as? String ?? "unknown"
        var acceptedIdentifiers = [UpdateStorage.targetBundleIdentifier]
        if let original = installedOriginalIdentifier(of: installed) { acceptedIdentifiers.append(original) }
        log.add("Bundle id: got \(identifier), accepted \(acceptedIdentifiers), running as \(Bundle.main.bundleIdentifier ?? "nil")")
        guard acceptedIdentifiers.contains(identifier) else {
            throw UpdateFailure.bundleIdentifierMismatch(got: identifier, expected: UpdateStorage.targetBundleIdentifier)
        }

        let buildValue = info["CFBundleVersion"]
        let build = integer(from: buildValue)
        log.add("Build: got \(String(describing: buildValue)), expected \(update.build)")
        guard build == update.build else {
            throw UpdateFailure.buildMismatch(got: buildValue.map { "\($0)" } ?? "unknown", expected: String(update.build))
        }

        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        if let expected = update.version, version != expected {
            log.add("Warning: version is \(version), version.json says \(expected)")
        }
        let commit = info["KestrelCommit"] as? String ?? "unknown"
        if !update.commit.isEmpty, commit != update.commit {
            log.add("Warning: commit is \(commit), version.json says \(update.commit)")
        }

        guard let executable = info["CFBundleExecutable"] as? String else {
            throw UpdateFailure.missingExecutable("Info.plist has no CFBundleExecutable")
        }
        let executableURL = bundle.appendingPathComponent(executable)
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: executableURL.path) else {
            throw UpdateFailure.missingExecutable("\(executable) is not in the bundle")
        }
        if !fileManager.isExecutableFile(atPath: executableURL.path) {
            log.add("Executable is not marked executable, fixing permissions")
            try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
        }
        log.add("Executable: \(executable), executable \(fileManager.isExecutableFile(atPath: executableURL.path))")
    }

    private static func integer(from value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func installedOriginalIdentifier(of installed: URL) -> String? {
        let url = installed.appendingPathComponent(LiveContainerHost.appInfoFileName)
        guard let data = try? Data(contentsOf: url),
              let info = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return info[UpdateStorage.originalBundleIdentifierKey] as? String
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
        (NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")) as? [String: Any])?["CFBundleVersion"].map { "\($0)" }
    }
}
