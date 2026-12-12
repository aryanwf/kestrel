import ARKit
import ImageIO
import SwiftUI

enum ARKey {
    static let enabled = "arMode"
    static let boxes3D = "arBoxes3D"
    static let dustMap = "arDustMap"
    static let dotsOnly = "arDotsOnly"
    static let intensity = "arIntensity"
    static let grid = "arGrid"
    static let autoPulse = "arAutoPulse"
    static let pulseInterval = "arPulseInterval"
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
    private static var defaults: UserDefaults { .standard }

    private static func bool(_ key: String, default value: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }

    static var enabled: Bool {
        get { defaults.bool(forKey: ARKey.enabled) }
        set { defaults.set(newValue, forKey: ARKey.enabled) }
    }

    static var effects: AREffects {
        AREffects(
            boxes3D: bool(ARKey.boxes3D, default: true),
            dustMap: bool(ARKey.dustMap, default: false),
            dotsOnly: bool(ARKey.dotsOnly, default: false),
            intensity: defaults.object(forKey: ARKey.intensity) == nil ? 0.7 : min(max(defaults.double(forKey: ARKey.intensity), 0.2), 1),
            grid: bool(ARKey.grid, default: true),
            autoPulse: bool(ARKey.autoPulse, default: false),
            pulseInterval: defaults.object(forKey: ARKey.pulseInterval) == nil ? 10 : max(defaults.double(forKey: ARKey.pulseInterval), 3))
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
