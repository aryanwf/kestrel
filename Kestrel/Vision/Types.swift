import Foundation
import CoreGraphics

struct Detection: Identifiable, Equatable {
    let id: UUID
    /// Class name as stored in the model, for example "car".
    let label: String
    let confidence: Float
    /// Normalized (0...1) rect with a top-left origin, relative to the upright camera frame.
    let rect: CGRect
}

struct DetectionResult {
    let detections: [Detection]
    /// Pixel size of the upright frame the detections were made on.
    let frameSize: CGSize
    let inferenceMs: Double
}

// MARK: Tracks

enum TrackCategory: String, CaseIterable {
    case veh = "VEH"
    case ped = "PED"
    case cyc = "CYC"
    case sig = "SIG"
    case sgn = "SGN"
    case anm = "ANM"
}

enum SignalState: String {
    case unknown = "UNKNOWN"
    case green = "GREEN"
    case amber = "AMBER"
    case red = "RED"
}

enum VehicleColour: String, CaseIterable {
    case black = "BLACK"
    case white = "WHITE"
    case silver = "SILVER"
    case gray = "GRAY"
    case red = "RED"
    case blue = "BLUE"
    case green = "GREEN"
    case yellow = "YELLOW"
    case orange = "ORANGE"
    case brown = "BROWN"
    case beige = "BEIGE"
}

/// A licence plate found on a vehicle. The rect is relative to the vehicle box (0...1), so it follows the vehicle.
struct PlateBox {
    var relRect: CGRect
    var confidence: Float
    var lastSeen: Double
}

/// Best view of a vehicle so far. `image` is at most 384 px on the long side, plates blacked out when the maskPlates setting is on.
struct BestCrop {
    var time: Double
    /// Normalized rect (top-left origin) in the full frame the crop was taken from.
    var rect: CGRect
    var score: Float
    var image: CGImage?
    /// True when at least one known plate area was blacked out.
    var plateMasked: Bool
    /// Increases every time the image is replaced.
    var version: Int
}

struct Track: Identifiable {
    /// Unique for the whole session.
    let id: Int
    let category: TrackCategory
    /// Per-category running number, 1-based (the `003` in `VEH 003`).
    var number: Int
    /// Short class label such as CAR, TRUCK, PERSON.
    var label: String
    var confidence: Float
    /// Smoothed normalized rect (top-left origin) valid at `rectTime`.
    var rect: CGRect
    var rectTime: Double
    /// Centre velocity in normalized frame units per second.
    var velocity: CGVector
    var firstSeen: Double
    /// Last time a detection was matched.
    var lastSeen: Double
    var hits: Int
    var misses: Int
    var colour: VehicleColour?
    var signal: SignalState
    /// Monocular range estimate in metres.
    var rangeM: Double?
    /// Positive: closing, negative: opening (m/s).
    var closingMps: Double?
    var plates: [PlateBox]
    /// Number of plate detector passes run on this vehicle.
    var plateChecks: Int
    var bestCrop: BestCrop?
    /// Parked / stopped / moving for vehicles; nil until there is enough evidence (and for non-vehicles).
    var status: VehicleStatus?

    var displayID: String {
        let n = String(number)
        return "\(category.rawValue) \(String(repeating: "0", count: max(0, 3 - n.count)))\(n)"
    }

    var isCoasting: Bool { misses > 0 }

    var closingMph: Double? { closingMps.map { $0 * 2.236_936 } }

    /// Rect extrapolated to time `t` (CACurrentMediaTime clock), capped to 0.25 s ahead.
    func predictedRect(at t: Double) -> CGRect {
        let dt = CGFloat(min(max(t - rectTime, 0), 0.25))
        return rect.offsetBy(dx: velocity.dx * dt, dy: velocity.dy * dt)
    }

    /// Plate rects in full-frame normalized coordinates at time `t`.
    func plateRects(at t: Double) -> [CGRect] {
        let r = predictedRect(at: t)
        return plates.map { p in
            CGRect(
                x: r.minX + p.relRect.minX * r.width,
                y: r.minY + p.relRect.minY * r.height,
                width: p.relRect.width * r.width,
                height: p.relRect.height * r.height
            )
        }
    }
}

struct SessionTotals {
    var veh = 0
    var ped = 0
    var cyc = 0
    var sig = 0
    var sgn = 0
    var anm = 0
    /// Unique plates (one per vehicle track).
    var plates = 0

    mutating func add(_ category: TrackCategory) {
        switch category {
        case .veh: veh += 1
        case .ped: ped += 1
        case .cyc: cyc += 1
        case .sig: sig += 1
        case .sgn: sgn += 1
        case .anm: anm += 1
        }
    }
}

enum DetectorChoice: String {
    case n
    case s

    var modelName: String { self == .n ? "ObjectDetector" : "ObjectDetectorS" }

    static let defaultsKey = "detectorModel"
}

struct PipelineSnapshot {
    var detections: [Detection]
    var tracks: [Track]
    var totals: SessionTotals
    var frameSize: CGSize
    var inferenceMs: Double
    var frameIndex: Int
    var mode: String
    /// Non-nil when the plate model returned something unexpected or failed to load.
    var plateStatus: String?
}
