import Foundation

/// UserDefaults keys. Use these with `@AppStorage`, except `geminiApiKey`, which lives in the Keychain
/// (use `Settings.geminiApiKey`; the name is also the Keychain account).
enum SettingsKey {
    static let geminiApiKey = "geminiApiKey"
    static let geminiModel = "geminiModel"
    static let watchlist = "watchlist"
    static let intelEnabled = "intelEnabled"
    static let sceneCalloutsEnabled = "sceneCalloutsEnabled"
    static let showPlates = "showPlates"
    static let maskPlates = "maskPlates"
    /// Old keys, only removed by `Settings.migrateIfNeeded`.
    static let detectorModel = "detectorModel"
    static let balancedUsesM = "balancedUsesM"
    static let perfMigration = "perfMigration"
    static let hudMigration = "hudMigration"
    static let perfProfile = "perfProfile"
    static let perfDebug = "perfDebug"
    static let benchmarkReport = "benchmarkReport"
    static let units = "units"
    static let cameraLens = "cameraLens"
    static let cleanRecording = "cleanRecording"
    static let recordMic = "recordMic"
    static let hostVehicleMode = "hostVehicleMode"
    static let trackerDebug = "trackerDebug"
    static let motionShutter = "motionShutter"
    static let escalationEnabled = "escalationEnabled"
    static let escalationModel = "escalationModel"
    static let strictDisplay = "strictDisplay"
    static let displayThreshold = "displayThreshold"
    static let vehicleIDThreshold = "vehicleIDThreshold"
    static let ignoreTiny = "ignoreTiny"
    static let apiTier = "apiTier"
    static let quotaLimits = "quotaLimits"
    static let aiProvider = "aiProvider"
    static let openRouterApiKey = "openRouterApiKey"
    static let openRouterModel = "openRouterModel"
    static let openRouterFallback = "openRouterFallback"
}

enum APITier: String, CaseIterable {
    case free
    case paid
}

/// Requests per minute, requests per day and tokens per minute for one model. 0 means "not entered".
struct ModelLimits: Codable, Equatable {
    var rpm = 0
    var rpd = 0
    var tpm = 0
}

struct WatchItem: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Free text, for example "silver C6 Corvette".
    var description: String
    /// Optional short name for the lock card, for example "Probablyroadlegal".
    var label: String = ""
}

enum Settings {
    static let defaultGeminiModel = "gemini-3.5-flash-lite"
    static let geminiModels = ["gemini-3.5-flash-lite", "gemini-3.8-flash", "gemini-4-hydrogen"]
    static let defaultEscalationModel = "gemini-3.8-flash"
    static let escalationModels = ["gemini-3.8-flash", "gemini-4-hydrogen", "gemini-4-neon", "gemini-3.6-flash"]

    /// Models that only work with a paid key.
    static let paidOnlyModels: Set<String> = ["gemini-4-neon"]

    static func modelLabel(_ model: String) -> String {
        paidOnlyModels.contains(model) ? model + " (paid only)" : model
    }

    private static var defaults: UserDefaults { .standard }

    private static func bool(_ key: String, default value: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }

    private static let keyLock = NSLock()
    private static var cachedKey: String?

    /// Stored in the Keychain. Any old UserDefaults value is migrated on first read, then deleted.
    static var geminiApiKey: String {
        get {
            keyLock.lock()
            defer { keyLock.unlock() }
            if let cachedKey { return cachedKey }
            var value = Keychain.get(SettingsKey.geminiApiKey) ?? ""
            if let old = defaults.string(forKey: SettingsKey.geminiApiKey) {
                let trimmed = old.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty, !trimmed.isEmpty, Keychain.set(trimmed, for: SettingsKey.geminiApiKey) {
                    value = trimmed
                }
                if !value.isEmpty || trimmed.isEmpty { defaults.removeObject(forKey: SettingsKey.geminiApiKey) }
            }
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            cachedKey = value
            return value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            keyLock.lock()
            defer { keyLock.unlock() }
            Keychain.set(trimmed, for: SettingsKey.geminiApiKey)
            defaults.removeObject(forKey: SettingsKey.geminiApiKey)
            cachedKey = trimmed
        }
    }

    static var geminiModel: String {
        get {
            let value = defaults.string(forKey: SettingsKey.geminiModel) ?? ""
            return value.isEmpty ? defaultGeminiModel : value
        }
        set { defaults.set(newValue, forKey: SettingsKey.geminiModel) }
    }


    static let defaultOpenRouterModel = "nvidia/nemotron-3.5-super-vl:free"

    static var aiProvider: VisionProviderID {
        get { VisionProviderID(rawValue: defaults.string(forKey: SettingsKey.aiProvider) ?? "") ?? .gemini }
        set { defaults.set(newValue.rawValue, forKey: SettingsKey.aiProvider) }
    }

    private static var cachedOpenRouterKey: String?

    static var openRouterApiKey: String {
        get {
            keyLock.lock()
            defer { keyLock.unlock() }
            if let cachedOpenRouterKey { return cachedOpenRouterKey }
            let value = (Keychain.get(SettingsKey.openRouterApiKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            cachedOpenRouterKey = value
            return value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            keyLock.lock()
            defer { keyLock.unlock() }
            Keychain.set(trimmed, for: SettingsKey.openRouterApiKey)
            cachedOpenRouterKey = trimmed
        }
    }

    static var openRouterModel: String {
        get {
            let value = (defaults.string(forKey: SettingsKey.openRouterModel) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? defaultOpenRouterModel : value
        }
        set { defaults.set(newValue, forKey: SettingsKey.openRouterModel) }
    }

    static var openRouterFallbackIsSet: Bool { defaults.object(forKey: SettingsKey.openRouterFallback) != nil }

    static var openRouterFallback: Bool {
        get { bool(SettingsKey.openRouterFallback, default: !openRouterApiKey.isEmpty) }
        set { defaults.set(newValue, forKey: SettingsKey.openRouterFallback) }
    }

    /// Unsure, locked and watchlist vehicles are asked again with this stronger model.
    static var escalationEnabled: Bool {
        get { bool(SettingsKey.escalationEnabled, default: true) }
        set { defaults.set(newValue, forKey: SettingsKey.escalationEnabled) }
    }

    static var escalationModel: String {
        get {
            let value = defaults.string(forKey: SettingsKey.escalationModel) ?? ""
            return value.isEmpty ? defaultEscalationModel : value
        }
        set { defaults.set(newValue, forKey: SettingsKey.escalationModel) }
    }

    static var intelEnabled: Bool {
        get { bool(SettingsKey.intelEnabled, default: true) }
        set { defaults.set(newValue, forKey: SettingsKey.intelEnabled) }
    }

    static var sceneCalloutsEnabled: Bool {
        get { bool(SettingsKey.sceneCalloutsEnabled, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.sceneCalloutsEnabled) }
    }

    static var showPlates: Bool {
        get { bool(SettingsKey.showPlates, default: true) }
        set { defaults.set(newValue, forKey: SettingsKey.showPlates) }
    }

    /// Black out plates on the HUD plate box and vehicle crops. Off by default.
    static var maskPlates: Bool {
        get { bool(SettingsKey.maskPlates, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.maskPlates) }
    }

    /// FAST, BALANCED (default, YOLO26m) or MAX. The old detector setting (n / s) is ignored: it was mostly the
    /// untouched default, so everyone starts on BALANCED.
    static var perfProfile: PerfProfile {
        get {
            if let raw = defaults.string(forKey: SettingsKey.perfProfile), let value = PerfProfile(rawValue: raw) { return value }
            return .balanced
        }
        set { defaults.set(newValue.rawValue, forKey: SettingsKey.perfProfile) }
    }

    /// Runs once at launch. Version 2 (YOLO26m by default) resets a profile that an earlier build derived from the old
    /// detector setting; picks made after this change are kept.
    static func migrateIfNeeded() {
        // Version 1 of the plain HUD: metric units and no scene callouts, once. Anything changed later is kept.
        if defaults.integer(forKey: SettingsKey.hudMigration) < 1 {
            defaults.set("metric", forKey: SettingsKey.units)
            defaults.set(false, forKey: SettingsKey.sceneCalloutsEnabled)
            defaults.removeObject(forKey: "unitName")
            defaults.set(1, forKey: SettingsKey.hudMigration)
        }
        guard defaults.integer(forKey: SettingsKey.perfMigration) < 2 else { return }
        defaults.set(PerfProfile.balanced.rawValue, forKey: SettingsKey.perfProfile)
        defaults.removeObject(forKey: SettingsKey.detectorModel)
        defaults.removeObject(forKey: SettingsKey.balancedUsesM)
        defaults.set(2, forKey: SettingsKey.perfMigration)
    }

    /// Show the per-stage timing line in the debug text.
    static var perfDebug: Bool {
        get { bool(SettingsKey.perfDebug, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.perfDebug) }
    }

    /// "metric" (default) or "imperial".
    static var units: String {
        get { defaults.string(forKey: SettingsKey.units) ?? "metric" }
        set { defaults.set(newValue, forKey: SettingsKey.units) }
    }

    /// "wide" or "ultraWide".
    static var cameraLens: String {
        get { defaults.string(forKey: SettingsKey.cameraLens) ?? "wide" }
        set { defaults.set(newValue, forKey: SettingsKey.cameraLens) }
    }

    /// Hide the settings and record buttons while recording.
    static var cleanRecording: Bool {
        get { bool(SettingsKey.cleanRecording, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.cleanRecording) }
    }

    /// Record microphone audio with the screen. Off by default.
    static var recordMic: Bool {
        get { bool(SettingsKey.recordMic, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.recordMic) }
    }

    /// Identify the car the phone is sitting in from interior clues (Gemini).
    static var hostVehicleMode: Bool {
        get { bool(SettingsKey.hostVehicleMode, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.hostVehicleMode) }
    }

    /// Show tentative / lost tracks, raw detections and the camera-motion readout.
    static var trackerDebug: Bool {
        get { bool(SettingsKey.trackerDebug, default: false) }
        set { defaults.set(newValue, forKey: SettingsKey.trackerDebug) }
    }

    /// Cap the exposure time while driving in good light, to reduce motion blur.
    static var motionShutter: Bool {
        get { bool(SettingsKey.motionShutter, default: true) }
        set { defaults.set(newValue, forKey: SettingsKey.motionShutter) }
    }

    /// Strict display: only show objects and IDs the app is confident about. Off shows everything the tracker keeps.
    static var strictDisplay: Bool {
        get { bool(SettingsKey.strictDisplay, default: true) }
        set { defaults.set(newValue, forKey: SettingsKey.strictDisplay) }
    }

    static let defaultDisplayThreshold = 0.60
    static let defaultVehicleIDThreshold = 0.75

    /// Smoothed track confidence needed to show a box (0.30...0.90).
    static var displayThreshold: Double {
        get {
            guard defaults.object(forKey: SettingsKey.displayThreshold) != nil else { return defaultDisplayThreshold }
            return min(max(defaults.double(forKey: SettingsKey.displayThreshold), 0.3), 0.9)
        }
        set { defaults.set(newValue, forKey: SettingsKey.displayThreshold) }
    }

    /// Fused vehicle ID confidence needed to show a make and model (0.50...0.95).
    static var vehicleIDThreshold: Double {
        get {
            guard defaults.object(forKey: SettingsKey.vehicleIDThreshold) != nil else { return defaultVehicleIDThreshold }
            return min(max(defaults.double(forKey: SettingsKey.vehicleIDThreshold), 0.5), 0.95)
        }
        set { defaults.set(newValue, forKey: SettingsKey.vehicleIDThreshold) }
    }

    /// Strict display hides very small (far away) boxes.
    static var ignoreTiny: Bool {
        get { bool(SettingsKey.ignoreTiny, default: true) }
        set { defaults.set(newValue, forKey: SettingsKey.ignoreTiny) }
    }

    /// FREE (default) or PAID. Decides the rate limiting and which features are throttled.
    static var apiTier: APITier {
        get { APITier(rawValue: defaults.string(forKey: SettingsKey.apiTier) ?? "") ?? .free }
        set { defaults.set(newValue.rawValue, forKey: SettingsKey.apiTier) }
    }

    /// Conservative free-tier numbers used until the real ones are entered from the AI Studio rate-limit page.
    static func defaultLimits(for model: String) -> ModelLimits {
        if QuotaManager.isOpenRouter(model) { return ModelLimits(rpm: 20, rpd: 50, tpm: 0) }
        if GeminiClient.isLite(model) { return ModelLimits(rpm: 10, rpd: 500, tpm: 0) }
        return ModelLimits(rpm: 5, rpd: 100, tpm: 0)
    }

    /// Limits typed in by the user (0 where blank).
    static func enteredLimits(for model: String) -> ModelLimits {
        decodeLimits(defaults.string(forKey: SettingsKey.quotaLimits) ?? "")[model] ?? ModelLimits()
    }

    static func setEnteredLimits(_ limits: ModelLimits, for model: String) {
        var all = decodeLimits(defaults.string(forKey: SettingsKey.quotaLimits) ?? "")
        all[model] = limits
        if let data = try? JSONEncoder().encode(all), let text = String(data: data, encoding: .utf8) {
            defaults.set(text, forKey: SettingsKey.quotaLimits)
        }
    }

    /// Entered limits, with the defaults filling any blank field. TPM stays 0 (not enforced) when blank.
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

    /// The escalation model actually used: paid-only models fall back to the default on the free tier.
    static var effectiveEscalationModel: String {
        let model = escalationModel
        return apiTier == .free && paidOnlyModels.contains(model) ? defaultEscalationModel : model
    }

    static var isMetric: Bool { units == "metric" }

    static var watchlist: [WatchItem] {
        get { decodeWatchlist(defaults.string(forKey: SettingsKey.watchlist) ?? "") }
        set { defaults.set(encodeWatchlist(newValue), forKey: SettingsKey.watchlist) }
    }

    /// The watchlist is stored as a JSON string so it works with `@AppStorage`.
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
