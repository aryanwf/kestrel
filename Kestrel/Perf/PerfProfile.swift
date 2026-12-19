import Foundation

enum PerfProfile: String, CaseIterable, Sendable {
    case fast
    case balanced
    case maximum = "max"
    case ultra

    static var current: PerfProfile { Settings.perfProfile }

    var title: String {
        switch self {
        case .fast: return "FAST"
        case .balanced: return "BALANCED"
        case .maximum: return "MAX"
        case .ultra: return "ULTRA"
        }
    }

    var summary: String {
        switch self {
        case .fast: return "1080p60, YOLO26n. Lowest latency and heat; plates every 2nd detection on 3 vehicles."
        case .balanced: return "1080p45, YOLO26l. Plates on 5 vehicles every detection, always-accurate lock, more ID crops."
        case .maximum: return "1080p30, YOLO26l on every frame, plates every frame, the most ID crops. Hottest."
        case .ultra: return "Most accurate. YOLO26x at 30 fps. Uses more power."
        }
    }

    var cameraFPS: Int {
        switch self {
        case .fast: return 60
        case .balanced: return 45
        case .maximum, .ultra: return 30
        }
    }

    var hudHz: Double { Double(cameraFPS) }

    var colourEvery: Int {
        switch self {
        case .fast: return 6
        case .balanced: return 3
        case .maximum, .ultra: return 2
        }
    }

    var printsPerFrame: Int {
        switch self {
        case .fast: return 2
        case .balanced: return 3
        case .maximum, .ultra: return 4
        }
    }

    var classifierPerWindow: Int {
        switch self {
        case .fast: return 1
        case .balanced, .maximum, .ultra: return 3
        }
    }

    var galleryMinAdd: Double {
        switch self {
        case .fast: return 0.5
        case .balanced: return 0.3
        case .maximum, .ultra: return 0.25
        }
    }

    var lockAlwaysAccurate: Bool { self != .fast }

    func isHot(_ thermal: ProcessInfo.ThermalState) -> Bool {
        thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    func detector(thermal: ProcessInfo.ThermalState) -> DetectorChoice {
        switch self {
        case .fast: return .n
        case .ultra:
            if thermal.rawValue >= ProcessInfo.ThermalState.critical.rawValue { return .m }
            return thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? .l : .x
        case .balanced, .maximum:
            if thermal.rawValue >= ProcessInfo.ThermalState.critical.rawValue { return .s }
            return thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? .m : .l
        }
    }

    func detectHz(thermal: ProcessInfo.ThermalState, adaptiveHalved: Bool) -> Int {
        let hot = isHot(thermal)
        switch self {
        case .fast: return (hot || adaptiveHalved) ? 30 : 60
        case .balanced: return (hot || adaptiveHalved) ? 30 : 45
        case .maximum, .ultra: return thermal == .critical ? 15 : 30
        }
    }

    func platePlan(thermal: ProcessInfo.ThermalState) -> (every: Int, count: Int)? {
        if thermal == .critical { return nil }
        let hot = isHot(thermal)
        switch self {
        case .fast: return hot ? (6, 3) : (2, 3)
        case .balanced: return hot ? (3, 3) : (1, 5)
        case .maximum, .ultra: return hot ? (2, 5) : (1, 5)
        }
    }
}
