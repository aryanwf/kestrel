import Foundation
import CoreGraphics
import Vision

struct Detection: Identifiable, Equatable {
    let id: UUID

    let label: String
    let confidence: Float

    let rect: CGRect
}

struct DetectionResult {
    let detections: [Detection]

    let frameSize: CGSize
    let inferenceMs: Double

    var captureTime: Double = 0
}

enum TrackCategory: String, CaseIterable {
    case veh = "VEH"
    case ped = "PED"
    case cyc = "CYC"
    case sig = "SIG"
    case sgn = "SGN"
    case anm = "ANM"

    case obj = "OBJ"
}

enum TrackLifecycle {
    case tentative
    case confirmed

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

struct PlateBox {
    var relRect: CGRect
    var confidence: Float
    var lastSeen: Double
}

struct BestCrop {
    var time: Double

    var rect: CGRect
    var score: Float
    var image: CGImage?

    var plateMasked: Bool

    var version: Int
}

struct Track: Identifiable, Sendable {
    let id: Int
    let category: TrackCategory

    var number: Int

    var label: String
    var confidence: Float

    var rect: CGRect
    var rectTime: Double

    var velocity: CGVector
    var firstSeen: Double

    var lastSeen: Double
    var hits: Int
    var misses: Int
    var colour: VehicleColour?
    var signal: SignalState

    var rangeM: Double?

    var closingMps: Double?
    var plates: [PlateBox]

    var plateChecks: Int
    var bestCrop: BestCrop?

    var status: VehicleStatus?

    var motionTime: Double = 0

    var growth: Double = 0
    var lifecycle: TrackLifecycle = .confirmed

    var measured: CGRect?

    nonisolated(unsafe) var featurePrint: VNFeaturePrintObservation?

    var displayable = true

    var strictVisibility = false

    var labelDominant = true

    var rangeStable = true

    func isVisible(at t: Double) -> Bool {
        guard displayable else { return false }
        if strictVisibility, misses > 0, t - lastSeen > DisplayPolicy.fadeSeconds { return false }
        return true
    }

    var displayID: String {
        let n = String(number)
        return "\(category.rawValue) \(String(repeating: "0", count: max(0, 3 - n.count)))\(n)"
    }

    var isCoasting: Bool { misses > 3 }

    var closingMph: Double? { closingMps.map { $0 * 2.236_936 } }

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

    static func softElapsed(_ e: Double) -> Double {
        let linear = 0.10
        let extra = 0.08
        return e <= linear ? e : linear + extra * (1 - exp(-(e - linear) / extra))
    }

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

    func opacity(at t: Double) -> Double {
        if misses == 0 { return 1 }
        let age = t - lastSeen
        return max(0, min(1, 1 - (age - 0.2) / 0.3))
    }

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
    case l
    case x

    var modelName: String {
        switch self {
        case .n: return "ObjectDetector"
        case .s: return "ObjectDetectorS"
        case .m: return "ObjectDetectorM"
        case .l: return "ObjectDetectorL"
        case .x: return "ObjectDetectorX"
        }
    }

    var letter: String { rawValue.uppercased() }
    var title: String { "YOLO26" + letter }
}

struct PipelineSnapshot: Sendable {
    var detections: [Detection]
    var tracks: [Track]
    var totals: SessionTotals
    var frameSize: CGSize
    var inferenceMs: Double
    var frameIndex: Int
    var mode: String

    var plateStatus: String?

    var rateNotice: String?

    var tracker = TrackerInfo()

    var debugTracks: [Track] = []
}

struct TrackerInfo: Equatable {
    var confirmed = 0
    var tentative = 0
    var lost = 0

    var cmcDX = 0.0
    var cmcDY = 0.0
    var cmcScale = 0.0
    var gyroOK = false
    var visualOK = false

    var gyroGain = 0.0
    var visualMs = 0.0
}
