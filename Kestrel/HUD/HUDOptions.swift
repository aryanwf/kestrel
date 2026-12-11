import Foundation

extension SettingsKey {

    static let visualStyle = "visualStyle"
    static let showTrails = "showTrails"
    static let showSilhouette = "showSilhouette"
    static let followLock = "followLock"
}

enum VisualStyle: String, CaseIterable {
    case futuristic
    case minimal

    var title: String { self == .futuristic ? "Futuristic" : "Minimal" }
}

struct HUDOptions: Equatable {
    var style = VisualStyle.futuristic
    var trails = true
    var silhouette = true

    static func read() -> HUDOptions {
        let defaults = UserDefaults.standard
        var options = HUDOptions()
        if let raw = defaults.string(forKey: SettingsKey.visualStyle), let style = VisualStyle(rawValue: raw) {
            options.style = style
        }
        options.trails = (defaults.object(forKey: SettingsKey.showTrails) as? Bool) ?? true
        options.silhouette = (defaults.object(forKey: SettingsKey.showSilhouette) as? Bool) ?? true
        return options
    }

    static var followEnabled: Bool {
        UserDefaults.standard.bool(forKey: SettingsKey.followLock)
    }
}
