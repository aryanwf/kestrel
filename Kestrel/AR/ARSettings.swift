import ARKit
import ImageIO
import SwiftUI

enum ARKey {
    static let enabled = "arMode"
    static let boxes3D = "arBoxes3D"
}

enum ARSupport {
    static let isAvailable = ARWorldTrackingConfiguration.isSupported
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

    static var boxes3D: Bool { bool(ARKey.boxes3D, default: true) }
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
