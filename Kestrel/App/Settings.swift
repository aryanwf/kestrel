import Foundation
import os

enum KeychainAccount {
    static let geminiApiKey = "geminiApiKey"
    static let openRouterApiKey = "openRouterApiKey"
}

enum MeasurementUnits: String, CaseIterable, SettingValue {
    case metric
    case imperial
}

extension PerfProfile: SettingValue {}
extension APITier: SettingValue {}
extension VisionProviderID: SettingValue {}
extension CameraLens: SettingValue {}

enum SettingsKey {
    static let legacyGeminiApiKey = SettingKey<String>(KeychainAccount.geminiApiKey, default: "")
    static let geminiModel = SettingKey<String>.nonEmpty("geminiModel", default: Settings.defaultGeminiModel)
    static let watchlist = SettingKey<String>("watchlist", default: "[]")
    static let intelEnabled = SettingKey("intelEnabled", default: true)
    static let sceneCalloutsEnabled = SettingKey("sceneCalloutsEnabled", default: false)
    static let showPlates = SettingKey("showPlates", default: true)
    static let maskPlates = SettingKey("maskPlates", default: false)

    static let detectorModel = SettingKey<String>("detectorModel", default: "")
    static let balancedUsesM = SettingKey("balancedUsesM", default: false)
    static let legacyUnitName = SettingKey<String>("unitName", default: "")
    static let perfMigration = SettingKey("perfMigration", default: 0)
    static let hudMigration = SettingKey("hudMigration", default: 0)
    static let perfProfile = SettingKey("perfProfile", default: PerfProfile.balanced)
    static let perfDebug = SettingKey("perfDebug", default: false)
    static let benchmarkReport = SettingKey<String>("benchmarkReport", default: "")
    static let units = SettingKey("units", default: MeasurementUnits.metric)
    static let cameraLens = SettingKey("cameraLens", default: CameraLens.wide)
    static let cleanRecording = SettingKey("cleanRecording", default: false)
    static let recordMic = SettingKey("recordMic", default: false)
    static let hostVehicleMode = SettingKey("hostVehicleMode", default: false)
    static let trackerDebug = SettingKey("trackerDebug", default: false)
    static let motionShutter = SettingKey("motionShutter", default: true)
    static let escalationEnabled = SettingKey("escalationEnabled", default: true)
    static let escalationModel = SettingKey<String>.nonEmpty("escalationModel", default: Settings.defaultEscalationModel)
    static let strictDisplay = SettingKey("strictDisplay", default: true)
    static let displayThreshold = SettingKey<Double>.clamped("displayThreshold", default: 0.60, to: 0.3...0.9)
    static let vehicleIDThreshold = SettingKey<Double>.clamped("vehicleIDThreshold", default: 0.75, to: 0.5...0.95)
    static let ignoreTiny = SettingKey("ignoreTiny", default: true)
    static let apiTier = SettingKey("apiTier", default: APITier.free)
    static let quotaLimits = SettingKey<String>("quotaLimits", default: "")
    static let quotaUsage = SettingKey<String>("quotaUsage", default: "")
    static let aiProvider = SettingKey("aiProvider", default: VisionProviderID.gemini)
    static let openRouterModel = SettingKey<String>("openRouterModel", default: Settings.defaultOpenRouterModel) { value in
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Settings.defaultOpenRouterModel : trimmed
    }
    static let openRouterFallback = SettingKey("openRouterFallback", default: false)
    static let autoUpdateCheck = SettingKey("autoUpdateCheck", default: true)
    static let showUpdateBanner = SettingKey("showUpdateBanner", default: true)
    static let autoDownloadUpdates = SettingKey("autoDownloadUpdates", default: true)
    static let updatesWifiOnly = SettingKey("updatesWifiOnly", default: true)
    static let dismissedUpdateBuild = SettingKey("dismissedUpdateBuild", default: 0)
}

enum APITier: String, CaseIterable {
    case free
    case paid
}

struct ModelLimits: Codable, Equatable {
    var rpm = 0
    var rpd = 0
    var tpm = 0
}

struct WatchItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var description: String
    var label: String = ""
}

private struct CachedAPIKeys {
    var gemini: String?
    var openRouter: String?
}

enum Settings {
    static let defaultGeminiModel = "gemini-3.5-flash-lite"
    static let geminiModels = ["gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-4-hydrogen"]
    static let defaultEscalationModel = "gemini-3.8-flash"
    static let escalationModels = ["gemini-3.8-flash", "gemini-4-hydrogen", "gemini-4-neon", "gemini-3.6-flash"]
    static let defaultOpenRouterModel = "nvidia/nemotron-3.5-super-vl:free"
    static let defaultDisplayThreshold = SettingsKey.displayThreshold.defaultValue
    static let defaultVehicleIDThreshold = SettingsKey.vehicleIDThreshold.defaultValue

    static let paidOnlyModels: Set<String> = ["gemini-4-neon"]

    static func modelLabel(_ model: String) -> String {
        paidOnlyModels.contains(model) ? model + " (paid only)" : model
    }

    static var store: SettingsStore { .standard }

    private static let apiKeys = OSAllocatedUnfairLock(initialState: CachedAPIKeys())

    static var geminiApiKey: String {
        get {
            apiKeys.withLock { cache in
                if let cached = cache.gemini { return cached }
                var value = Keychain.get(KeychainAccount.geminiApiKey) ?? ""
                if let old = store.storedValue(SettingsKey.legacyGeminiApiKey) {
                    let trimmed = old.trimmingCharacters(in: .whitespacesAndNewlines)
                    if value.isEmpty, !trimmed.isEmpty, Keychain.set(trimmed, for: KeychainAccount.geminiApiKey) {
                        value = trimmed
                    }
                    if !value.isEmpty || trimmed.isEmpty { store.reset(SettingsKey.legacyGeminiApiKey) }
                }
                value = value.trimmingCharacters(in: .whitespacesAndNewlines)
                cache.gemini = value
                return value
            }
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            apiKeys.withLock { cache in
                Keychain.set(trimmed, for: KeychainAccount.geminiApiKey)
                store.reset(SettingsKey.legacyGeminiApiKey)
                cache.gemini = trimmed
            }
        }
    }

    static var openRouterApiKey: String {
        get {
            apiKeys.withLock { cache in
                if let cached = cache.openRouter { return cached }
                let value = (Keychain.get(KeychainAccount.openRouterApiKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                cache.openRouter = value
                return value
            }
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            apiKeys.withLock { cache in
                Keychain.set(trimmed, for: KeychainAccount.openRouterApiKey)
                cache.openRouter = trimmed
            }
        }
    }

    static var geminiModel: String { store[SettingsKey.geminiModel] }
    static var aiProvider: VisionProviderID { store[SettingsKey.aiProvider] }
    static var openRouterModel: String { store[SettingsKey.openRouterModel] }

    static var openRouterFallbackIsSet: Bool { store.isSet(SettingsKey.openRouterFallback) }

    static var openRouterFallback: Bool {
        get { store.storedValue(SettingsKey.openRouterFallback) ?? !openRouterApiKey.isEmpty }
        set { store[SettingsKey.openRouterFallback] = newValue }
    }

    static var autoUpdateCheck: Bool { store[SettingsKey.autoUpdateCheck] }
    static var autoDownloadUpdates: Bool { store[SettingsKey.autoDownloadUpdates] }
    static var updatesWifiOnly: Bool { store[SettingsKey.updatesWifiOnly] }
    static var escalationEnabled: Bool { store[SettingsKey.escalationEnabled] }
    static var escalationModel: String { store[SettingsKey.escalationModel] }
    static var intelEnabled: Bool { store[SettingsKey.intelEnabled] }
    static var sceneCalloutsEnabled: Bool { store[SettingsKey.sceneCalloutsEnabled] }
    static var showPlates: Bool { store[SettingsKey.showPlates] }
    static var maskPlates: Bool { store[SettingsKey.maskPlates] }

    static var perfProfile: PerfProfile {
        get { store[SettingsKey.perfProfile] }
        set { store[SettingsKey.perfProfile] = newValue }
    }

    static func migrateIfNeeded() {
        if store[SettingsKey.hudMigration] < 1 {
            store[SettingsKey.units] = .metric
            store[SettingsKey.sceneCalloutsEnabled] = false
            store.reset(SettingsKey.legacyUnitName)
            store[SettingsKey.hudMigration] = 1
        }
        guard store[SettingsKey.perfMigration] < 2 else { return }
        store[SettingsKey.perfProfile] = .balanced
        store.reset(SettingsKey.detectorModel)
        store.reset(SettingsKey.balancedUsesM)
        store[SettingsKey.perfMigration] = 2
    }

    static var perfDebug: Bool { store[SettingsKey.perfDebug] }
    static var units: MeasurementUnits { store[SettingsKey.units] }
    static var cameraLens: CameraLens { store[SettingsKey.cameraLens] }
    static var cleanRecording: Bool { store[SettingsKey.cleanRecording] }
    static var recordMic: Bool { store[SettingsKey.recordMic] }
    static var hostVehicleMode: Bool { store[SettingsKey.hostVehicleMode] }
    static var trackerDebug: Bool { store[SettingsKey.trackerDebug] }
    static var motionShutter: Bool { store[SettingsKey.motionShutter] }
    static var strictDisplay: Bool { store[SettingsKey.strictDisplay] }
    static var displayThreshold: Double { store[SettingsKey.displayThreshold] }
    static var vehicleIDThreshold: Double { store[SettingsKey.vehicleIDThreshold] }
    static var ignoreTiny: Bool { store[SettingsKey.ignoreTiny] }
    static var apiTier: APITier { store[SettingsKey.apiTier] }

    static func defaultLimits(for model: String) -> ModelLimits {
        if QuotaManager.isOpenRouter(model) { return ModelLimits(rpm: 20, rpd: 50, tpm: 0) }
        if GeminiClient.isLite(model) { return ModelLimits(rpm: 10, rpd: 500, tpm: 0) }
        return ModelLimits(rpm: 5, rpd: 100, tpm: 0)
    }

    static func enteredLimits(for model: String) -> ModelLimits {
        decodeLimits(store[SettingsKey.quotaLimits])[model] ?? ModelLimits()
    }

    static func setEnteredLimits(_ limits: ModelLimits, for model: String) {
        var all = decodeLimits(store[SettingsKey.quotaLimits])
        all[model] = limits
        if let data = try? JSONEncoder().encode(all), let text = String(data: data, encoding: .utf8) {
            store[SettingsKey.quotaLimits] = text
        }
    }

    static func limits(for model: String) -> ModelLimits {
        let entered = enteredLimits(for: model)
        let fallback = defaultLimits(for: model)
        return ModelLimits(
            rpm: entered.rpm > 0 ? entered.rpm : fallback.rpm,
            rpd: entered.rpd > 0 ? entered.rpd : fallback.rpd,
            tpm: max(0, entered.tpm)
        )
    }

    private static func decodeLimits(_ json: String) -> [String: ModelLimits] {
        guard let data = json.data(using: .utf8), !data.isEmpty,
              let all = try? JSONDecoder().decode([String: ModelLimits].self, from: data) else { return [:] }
        return all
    }

    static var effectiveEscalationModel: String {
        let model = escalationModel
        return apiTier == .free && paidOnlyModels.contains(model) ? defaultEscalationModel : model
    }

    static var isMetric: Bool { units == .metric }

    static var watchlist: [WatchItem] { decodeWatchlist(store[SettingsKey.watchlist]) }

    static func decodeWatchlist(_ json: String) -> [WatchItem] {
        guard let data = json.data(using: .utf8), !data.isEmpty,
              let items = try? JSONDecoder().decode([WatchItem].self, from: data) else { return [] }
        return items
    }

    static func encodeWatchlist(_ items: [WatchItem]) -> String {
        guard let data = try? JSONEncoder().encode(items), let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }
}
