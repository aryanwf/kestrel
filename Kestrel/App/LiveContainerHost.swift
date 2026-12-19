import Foundation
import ObjectiveC
import UIKit

enum LiveContainerHost {
    static let applicationsFolderName = "Applications"
    static let appInfoFileName = "LCAppInfo.plist"
    static let launchURLKey = "__PayloadURL"

    static var isGuest: Bool { getenv("LC_HOME_PATH") != nil }
    static var isMultitask: Bool { getenv("LP_HOME_PATH") != nil }

    static var hostScheme: String {
        hostValue("lcAppUrlScheme") as? String ?? "livecontainer"
    }

    static var hostBundleIdentifier: String? {
        (hostValue("lcMainBundle") as? Bundle)?.bundleIdentifier
    }

    static var launcherURL: URL {
        launchURL(bundleName: "ui")
    }

    static func launchURL(bundleName: String) -> URL {
        var components = URLComponents()
        components.scheme = hostScheme
        components.host = "livecontainer-launch"
        components.queryItems = [URLQueryItem(name: "bundle-name", value: bundleName)]
        return components.url ?? UpdateChecker.launcherURL
    }

    static func installedBundle() throws -> URL {
        guard isGuest else { throw UpdateFailure.notInLiveContainer }
        let bundle = URL(fileURLWithPath: Bundle.main.bundlePath).standardizedFileURL
        let applications = bundle.deletingLastPathComponent()
        let hasAppInfo = FileManager.default.fileExists(atPath: bundle.appendingPathComponent(appInfoFileName).path)
        guard bundle.pathExtension == "app", applications.lastPathComponent == applicationsFolderName, hasAppInfo else {
            throw UpdateFailure.unsupportedLayout
        }
        guard canWrite(in: applications) else { throw UpdateFailure.notWritable }
        return bundle
    }

    @MainActor
    static func relaunch(opening bundleName: String, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard !isMultitask,
              let hostBundleIdentifier,
              let workspaceType = NSClassFromString("LSApplicationWorkspace") as? NSObject.Type,
              let configurationType = NSClassFromString("_LSOpenConfiguration") as? NSObject.Type,
              let workspace = workspaceType.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue()
        else {
            completion(false)
            return
        }
        let selector = NSSelectorFromString("openApplicationWithBundleIdentifier:configuration:completionHandler:")
        guard let method = class_getInstanceMethod(object_getClass(workspace), selector) else {
            completion(false)
            return
        }
        let configuration = configurationType.init()
        configuration.setValue([launchURLKey: launchURL(bundleName: bundleName)], forKey: "frontBoardOptions")
        typealias OpenApplication = @convention(c) (AnyObject, Selector, NSString, AnyObject, @escaping @convention(block) (Bool, NSError?) -> Void) -> Void
        let open = unsafeBitCast(method_getImplementation(method), to: OpenApplication.self)
        open(workspace, selector, hostBundleIdentifier as NSString, configuration) { success, _ in
            if success {
                kill(getpid(), SIGKILL)
            } else {
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    private static func hostValue(_ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        guard isGuest, UserDefaults.responds(to: selector) else { return nil }
        return UserDefaults.perform(selector)?.takeUnretainedValue()
    }

    private static func canWrite(in directory: URL) -> Bool {
        let probe = directory.appendingPathComponent(".kestrel-write-test-\(UUID().uuidString)")
        do {
            try Data().write(to: probe)
            try FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }
}
