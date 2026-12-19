import Foundation

extension SettingsKey {
    static let visualStyle = SettingKey("visualStyle", default: VisualStyle.futuristic)
    static let showTrails = SettingKey("showTrails", default: true)
    static let showSilhouette = SettingKey("showSilhouette", default: true)
    static let followLock = SettingKey("followLock", default: false)
}

enum VisualStyle: String, CaseIterable, SettingValue {
    case futuristic
    case minimal

    var title: String { self == .futuristic ? "Futuristic" : "Minimal" }
}

struct HUDOptions: Equatable {
    var style = VisualStyle.futuristic
    var trails = true
    var silhouette = true

    static func read(from store: SettingsStore = .standard) -> HUDOptions {
        HUDOptions(
            style: store[SettingsKey.visualStyle],
            trails: store[SettingsKey.showTrails],
            silhouette: store[SettingsKey.showSilhouette]
        )
    }

    static var followEnabled: Bool {
        SettingsStore.standard[SettingsKey.followLock]
    }
}
