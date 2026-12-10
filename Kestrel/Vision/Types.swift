import Foundation
import CoreGraphics
import Vision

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
    /// Capture timestamp of the frame (CACurrentMediaTime clock), or 0 when unknown.
    var captureTime: Double = 0
}

// MARK: Tracks

enum TrackCategory: String, CaseIterable {
    case veh = "VEH"
    case ped = "PED"
    case cyc = "CYC"
    case sig = "SIG"
    case sgn = "SGN"
    case anm = "ANM"
    /// Everything else the detector knows (bench, chair, potted plant, backpack, ...).
    case obj = "OBJ"
}

enum TrackLifecycle {
    case tentative
    case confirmed
    /// Not matched for a while; hidden but kept so it can be found again.
    case lost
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

    /// Capture time of the frame `rect` belongs to (camera clock), used for ego-motion between detections.
    var motionTime: Double = 0
    /// Fractional size growth per second (about the box centre), in the ego-stabilised frame.
    var growth: Double = 0
    var lifecycle: TrackLifecycle = .confirmed
    /// Raw detection that was matched last (debug only).
    var measured: CGRect?
    /// Latest appearance embedding (may be nil until the first one is computed).
    var featurePrint: VNFeaturePrintObservation?

    /// Set by the tracker from the display policy: confident, big enough and stable. Always true when strict mode is off.
    var displayable = true
    /// Strict mode was on when `displayable` was set.
    var strictVisibility = false
    /// The smoothed class vote is clearly dominated by `label`.
    var labelDominant = true
    /// Range and closing speed are steady enough to show.
    var rangeStable = true

    /// Whether the HUD should draw this track at `t`. In strict mode a track that lost its detection for more than
    /// `DisplayPolicy.fadeSeconds` is no longer visible (the tracker still coasts it internally for re-ID).
    func isVisible(at t: Double) -> Bool {
        guard displayable else { return false }
        if strictVisibility, misses > 0, t - lastSeen > DisplayPolicy.fadeSeconds { return false }
        return true
    }

    var displayID: String {
        let n = String(number)
        return "\(category.rawValue) \(String(repeating: "0", count: max(0, 3 - n.count)))\(n)"
    }

    /// Unmatched for a few detections in a row (a single missed frame does not count).
    var isCoasting: Bool { misses > 3 }

    var closingMph: Double? { closingMps.map { $0 * 2.236_936 } }

    /// Rect extrapolated to time `t` (CACurrentMediaTime clock), capped to 0.25 s ahead. Includes the object's own
    /// motion and growth, then the camera's ego-motion (gyro + image registration) since the detection.
    func predictedRect(at t: Double) -> CGRect {
        let elapsed = min(max(t - rectTime, 0), 0.25)
        let dt = CGFloat(elapsed)
        var r = rect.offsetBy(dx: velocity.dx * dt, dy: velocity.dy * dt)
        if growth != 0 {
            let k = CGFloat(exp(max(-1, min(2, growth)) * elapsed))
            r = CGRect(x: r.midX - r.width * k / 2, y: r.midY - r.height * k / 2, width: r.width * k, height: r.height * k)
        }
        guard elapsed > 0, motionTime > 0 else { return r }
        return EgoMotion.shared.warp(r, from: motionTime, elapsed: elapsed)
    }

    /// Seconds of extrapolation: linear up to 0.10 s, then easing to a hard limit of 0.18 s, so a slow detector makes
    /// the box lag a little instead of running away with a stale velocity.
    static func softElapsed(_ e: Double) -> Double {
        let linear = 0.10
        let extra = 0.08
        return e <= linear ? e : linear + extra * (1 - exp(-(e - linear) / extra))
    }

    /// Rect for the camera content captured at `t` (CACurrentMediaTime clock), for drawing. Unlike `predictedRect`
    /// this counts from the capture time of the frame the box was measured on, so camera motion and the object's own
    /// motion are extrapolated over the same interval, and the object motion is soft-capped.
    func displayRect(at t: Double) -> CGRect {
        let base = motionTime > 0 ? motionTime : rectTime
        let raw = max(t - base, 0)
        let dt = CGFloat(Track.softElapsed(raw))
        var r = rect.offsetBy(dx: velocity.dx * dt, dy: velocity.dy * dt)
        if growth != 0 {
            let k = CGFloat(exp(max(-1, min(2, growth)) * Double(dt)))
            r = CGRect(x: r.midX - r.width * k / 2, y: r.midY - r.height * k / 2, width: r.width * k, height: r.height * k)
        }
        guard raw > 0, motionTime > 0 else { return r }
        let w = EgoMotion.shared.warp(r, from: motionTime, elapsed: min(raw, 0.2))
        guard w.midX.isFinite, w.midY.isFinite, w.width > 0, w.height > 0, r.width > 0, r.height > 0 else { return r }
        // A warp this large in a fraction of a second is a bad estimate, not a real camera move.
        var dx = w.midX - r.midX
        var dy = w.midY - r.midY
        let moved = (dx * dx + dy * dy).squareRoot()
        if moved > 0.15 {
            dx *= 0.15 / moved
            dy *= 0.15 / moved
        }
        let ratioW = w.width / r.width
        let ratioH = w.height / r.height
        let sw = (ratioW > 0.75 && ratioW < 1.33) ? w.width : r.width
        let sh = (ratioH > 0.75 && ratioH < 1.33) ? w.height : r.height
        return CGRect(x: r.midX + dx - sw / 2, y: r.midY + dy - sh / 2, width: sw, height: sh)
    }

    /// 1 while matched; fades to 0 between 0.2 s and 0.5 s after the last match.
    func opacity(at t: Double) -> Double {
        if misses == 0 { return 1 }
        let age = t - lastSeen
        return max(0, min(1, 1 - (age - 0.2) / 0.3))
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
    var obj = 0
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
        case .obj: obj += 1
        }
    }
}

enum DetectorChoice: String, CaseIterable {
    case n
    case s
    case m

    var modelName: String {
        switch self {
        case .n: return "ObjectDetector"
        case .s: return "ObjectDetectorS"
        case .m: return "ObjectDetectorM"
        }
    }

    var letter: String { rawValue.uppercased() }
    var title: String { "YOLO26" + letter }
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
    /// Tracker and camera-motion readout for the debug footer.
    var tracker = TrackerInfo()
    /// Unconfirmed and lost tracks, only filled while the tracker debug overlay is on.
    var debugTracks: [Track] = []
}

/// Readout of the tracker and camera motion compensation for the debug overlay.
struct TrackerInfo: Equatable {
    var confirmed = 0
    var tentative = 0
    var lost = 0
    /// Camera motion between the last two detections at the frame centre, in frame pixels.
    var cmcDX = 0.0
    var cmcDY = 0.0
    var cmcScale = 0.0
    var gyroOK = false
    var visualOK = false
    /// Measured / predicted gyro motion ratio (1 is perfect).
    var gyroGain = 0.0
    var visualMs = 0.0
}
