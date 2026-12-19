import ARKit
import ImageIO
import SwiftUI

enum ARKey {
    static let enabled = SettingKey("arMode", default: false)
    static let boxes3D = SettingKey("arBoxes3D", default: true)
    static let dustMap = SettingKey("arDustMap", default: false)
    static let dotsOnly = SettingKey("arDotsOnly", default: false)
    static let intensity = SettingKey<Double>.clamped("arIntensity", default: 0.7, to: 0.2...1)
    static let grid = SettingKey("arGrid", default: true)
    static let autoPulse = SettingKey("arAutoPulse", default: false)
    static let pulseInterval = SettingKey<Double>("arPulseInterval", default: 10) { max($0, 3) }

    static let all: [any SettingName] = [enabled, boxes3D, dustMap, dotsOnly, intensity, grid, autoPulse, pulseInterval]
}

enum ARSupport {
    static let isAvailable = ARWorldTrackingConfiguration.isSupported
}

struct AREffects: Equatable {
    var boxes3D = true
    var dustMap = false
    var dotsOnly = false
    var intensity = 0.7
    var grid = true
    var autoPulse = false
    var pulseInterval = 10.0
}

enum ARSettings {
    private static var store: SettingsStore { .standard }

    static var enabled: Bool {
        get { store[ARKey.enabled] }
        set { store[ARKey.enabled] = newValue }
    }

    static var effects: AREffects {
        AREffects(
            boxes3D: store[ARKey.boxes3D],
            dustMap: store[ARKey.dustMap],
            dotsOnly: store[ARKey.dotsOnly],
            intensity: store[ARKey.intensity],
            grid: store[ARKey.grid],
            autoPulse: store[ARKey.autoPulse],
            pulseInterval: store[ARKey.pulseInterval])
    }
}

enum ARStyle {
    static let tint = Color(red: 0.55, green: 0.84, blue: 1.0)
}

extension UIInterfaceOrientation {
    var imageOrientation: CGImagePropertyOrientation {
        switch self {
        case .portraitUpsideDown: return .left
        case .landscapeLeft: return .down
        case .landscapeRight: return .up
        default: return .right
        }
    }

    var captureAngle: Double {
        switch self {
        case .portraitUpsideDown: return 270
        case .landscapeLeft: return 180
        case .landscapeRight: return 0
        default: return 90
        }
    }
}
