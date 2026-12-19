import Foundation
import CoreGraphics
import QuartzCore

struct VehicleIntel: Equatable {
    enum State { case pending, partial, resolved, unresolved }

    var state: State = .pending
    var stage: VehicleStage = .pending
    var make = ""
    var model = ""
    var trim = ""

    var generation = ""

    var years = ""

    var generationConfidence: Double = 0
    var body = ""
    var color = ""

    var confidence: Double = 0

    var confirmed = false

    var badge: String?
    var spec: VehicleSpec?

    var alternatives: [VehicleAlternative] = []

    var agreeing = 0

    var display = "ID PENDING"

    var boxLine = "ID PENDING"

    var detailLines: [String] = []

    init() {}

    init(fused: FusedVehicleID, badge: String?) {
        self.badge = badge
        stage = fused.stage
        make = fused.make
        model = fused.model
        trim = fused.trim
        generation = fused.generation
        years = fused.years
        generationConfidence = fused.generationConfidence
        body = fused.body
        color = fused.color
        confidence = fused.confidence
        confirmed = fused.confirmed
        spec = fused.spec
        alternatives = fused.alternatives
        agreeing = fused.agreeing
        display = fused.display
        boxLine = fused.boxLine
        switch fused.stage {
        case .pending: state = .pending
        case .unresolved: state = .unresolved
        case .makeOnly: state = .partial
        case .model, .generation, .confirmed: state = .resolved
        }

        var lines: [String] = []
        if fused.stage.rawValue >= VehicleStage.generation.rawValue {
            if !generation.isEmpty {
                lines.append("GEN " + generation + (years.isEmpty ? "" : " // " + years))
            } else if !years.isEmpty {
                lines.append("YEARS " + years)
            }
        }
        if fused.stage.rawValue >= VehicleStage.model.rawValue, !trim.isEmpty { lines.append("TRIM " + trim) }
        if let spec, !spec.isEmpty { lines.append(spec.line) }
        if !fused.confirmed, let alt = fused.alternatives.first, alt.confidence >= 0.12 {
            lines.append("ALT: " + alt.label + String(format: " %.2f", alt.confidence))
        }
        detailLines = lines
    }
}

struct IntelTarget: Equatable {
    let trackID: String

    let label: String
    let description: String
    let manual: Bool
}

struct SceneCallout: Identifiable, Equatable {
    let id = UUID()

    let label: String
    let facts: [String]

    let rect: CGRect
    let created: CFTimeInterval
    let expires: CFTimeInterval

    var confidence: Double = 0
}

struct TargetIdent: Equatable {
    var label: String
    var detail: String
    var confidence: Double
}

@MainActor
protocol TargetLockDriving: AnyObject {
    var hasActiveLock: Bool { get }

    @discardableResult func lockTrack(displayID: String, watchLabel: String?) -> Bool
    func unlockTarget()
}

struct IntelJob {
    let kind: IntelKind
    let routes: [VisionRoute]
    var attempts = 0
    let expires: CFTimeInterval
    let isStale: () -> Bool
    let onStale: () -> Void
    let work: (VisionRoute) async throws -> Void
    let onFail: () -> Void

    init(kind: IntelKind, routes: [VisionRoute], ttl: CFTimeInterval = 25, isStale: @escaping () -> Bool = { false },
         onStale: @escaping () -> Void = {}, work: @escaping (VisionRoute) async throws -> Void, onFail: @escaping () -> Void) {
        self.kind = kind
        self.routes = routes
        self.expires = CACurrentMediaTime() + ttl
        self.isStale = isStale
        self.onStale = onStale
        self.work = work
        self.onFail = onFail
    }
}

enum IntelText {
    static func clean(_ text: String?) -> String {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "unknown", "n/a", "none", "null", "unsure", "?": return ""
        default: return value
        }
    }
}
