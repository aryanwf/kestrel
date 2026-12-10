import Foundation

/// How the phone's time and heat are spent. Stored in the `perfProfile` setting (`fast`, `balanced`, `max`).
///
/// - FAST: 1080p60 camera, YOLO26n. The old behaviour.
/// - BALANCED (default): 1080p45, YOLO26m. The extra 5.5 ms per frame goes into
///   plates on up to 5 vehicles, an always-accurate target lock and more crops for vehicle ID.
/// - MAX: 1080p30, YOLO26m on every frame, plates on every frame, the most crops for vehicle ID.
enum PerfProfile: String, CaseIterable {
    case fast
    case balanced
    case maximum = "max"

    static var current: PerfProfile { Settings.perfProfile }

    var title: String {
        switch self {
        case .fast: return "FAST"
        case .balanced: return "BALANCED"
        case .maximum: return "MAX"
        }
    }

    var summary: String {
        switch self {
        case .fast: return "1080p60, YOLO26n. Lowest latency and heat; plates every 2nd detection on 3 vehicles."
        case .balanced: return "1080p45, YOLO26m. Plates on 5 vehicles every detection, always-accurate lock, more ID crops."
        case .maximum: return "1080p30, YOLO26m on every frame, plates every frame, the most ID crops. Hottest."
        }
    }

    /// Camera frame rate asked for. Falls back to the next lower rate the camera offers.
    var cameraFPS: Int {
        switch self {
        case .fast: return 60
        case .balanced: return 45
        case .maximum: return 30
        }
    }

    /// Upper limit for the HUD canvas redraw rate (the lock and the boxes only change at the camera rate).
    var hudHz: Double { Double(cameraFPS) }

    /// Vehicle tracks get a colour vote and a gallery look every Nth analysed frame.
    var colourEvery: Int {
        switch self {
        case .fast: return 6
        case .balanced: return 3
        case .maximum: return 2
        }
    }

    /// Feature print crops requested per detector frame.
    var printsPerFrame: Int {
        switch self {
        case .fast: return 2
        case .balanced: return 3
        case .maximum: return 4
        }
    }

    /// Car classifier crops that may run in one detector window (the scheduler still checks the time budget).
    var classifierPerWindow: Int {
        switch self {
        case .fast: return 1
        case .balanced, .maximum: return 3
        }
    }

    /// Shortest time between two saved views of the same vehicle.
    var galleryMinAdd: Double {
        switch self {
        case .fast: return 0.5
        case .balanced: return 0.3
        case .maximum: return 0.25
        }
    }

    /// FAST may let the lock fall back to the cheaper Vision tracker level; the others keep `.accurate`.
    var lockAlwaysAccurate: Bool { self != .fast }

    func isHot(_ thermal: ProcessInfo.ThermalState) -> Bool {
        thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// BALANCED and MAX run YOLO26m. Only a critical thermal state swaps it for YOLO26s.
    func detector(thermal: ProcessInfo.ThermalState) -> DetectorChoice {
        switch self {
        case .fast: return .n
        case .balanced, .maximum: return thermal.rawValue >= ProcessInfo.ThermalState.critical.rawValue ? .s : .m
        }
    }

    /// Detector passes per second. FAST and BALANCED drop to 30 Hz when hot (serious for a while, or critical) or when
    /// the inference time is too high; MAX already runs at 30 Hz.
    func detectHz(thermal: ProcessInfo.ThermalState, adaptiveHalved: Bool) -> Int {
        let hot = isHot(thermal)
        switch self {
        case .fast: return (hot || adaptiveHalved) ? 30 : 60
        case .balanced: return (hot || adaptiveHalved) ? 30 : 45
        case .maximum: return thermal == .critical ? 15 : 30
        }
    }

    /// Plate detector plan: run every `every`th detector pass on up to `count` vehicles. Nil when off.
    func platePlan(thermal: ProcessInfo.ThermalState) -> (every: Int, count: Int)? {
        if thermal == .critical { return nil }
        let hot = isHot(thermal)
        switch self {
        case .fast: return hot ? (6, 3) : (2, 3)
        case .balanced: return hot ? (3, 3) : (1, 5)
        case .maximum: return hot ? (2, 5) : (1, 5)
        }
    }
}
