import Foundation
import CoreGraphics

struct DisplayPolicy: Equatable {
    var strict = false

    var threshold: Float = 0.6
    var idThreshold = 0.75
    var ignoreTiny = true

    static let minHits = 4

    static let hysteresis: Float = 0.1

    static let labelDominance: Float = 0.7

    static let voteAgreement = 0.7

    static let fadeSeconds = 0.2

    static var current: DisplayPolicy {
        DisplayPolicy(
            strict: Settings.strictDisplay,
            threshold: Float(Settings.displayThreshold),
            idThreshold: Settings.vehicleIDThreshold,
            ignoreTiny: Settings.ignoreTiny
        )
    }

    func threshold(for category: TrackCategory) -> Float {
        switch category {
        case .sig, .sgn: return min(threshold + 0.05, 0.95)
        case .obj: return min(threshold + 0.10, 0.95)
        case .veh, .ped, .cyc, .anm: return threshold
        }
    }

    func minArea(for category: TrackCategory) -> CGFloat {
        guard ignoreTiny else { return 0 }
        switch category {
        case .veh: return 0.006
        case .ped, .cyc: return 0.0015
        case .anm: return 0.002
        case .obj: return 0.003
        case .sgn: return 0.0005
        case .sig: return 0.0003
        }
    }

    static func decisive(best: Int, total: Int, minVotes: Int) -> Bool {
        total >= minVotes && Double(best) >= voteAgreement * Double(total)
    }
}

extension VehicleIntel {

    static let detailThreshold = 0.85

    func passes(_ policy: DisplayPolicy) -> Bool {
        guard policy.strict else { return state == .resolved || state == .partial }
        return stage.rawValue >= VehicleStage.model.rawValue && confidence >= policy.idThreshold
    }

    private func detailsAllowed(_ policy: DisplayPolicy) -> Bool {
        !policy.strict || confirmed || generationConfidence >= Self.detailThreshold
    }

    func shownBoxLine(_ policy: DisplayPolicy) -> String? {
        guard policy.strict else { return boxLine }
        guard passes(policy) else { return nil }
        if confirmed { return boxLine }
        var line = "\(make) \(model)"
        if detailsAllowed(policy), !years.isEmpty { line += " // " + years }
        return line
    }

    func shownDisplay(_ policy: DisplayPolicy) -> String {
        guard policy.strict else { return display }
        guard passes(policy) else { return stage == .unresolved ? "UNRESOLVED" : "ID PENDING" }
        var pieces: [String] = []
        if detailsAllowed(policy) {
            if !generation.isEmpty { pieces.append(generation) }
            if !years.isEmpty { pieces.append(years) }
        }
        var text = "\(make) \(model)"
        if !pieces.isEmpty { text += " // " + pieces.joined(separator: " // ") }
        if confirmed { text += " // CONFIRMED" }
        return text
    }

    func carName(_ policy: DisplayPolicy) -> String? {
        guard passes(policy), !make.isEmpty else { return nil }
        let name = CarName.make(make)
        return model.isEmpty ? name + "?" : name + " " + CarName.model(model)
    }

    func carYears(_ policy: DisplayPolicy) -> String? {
        guard passes(policy), detailsAllowed(policy), !years.isEmpty else { return nil }
        return years.replacingOccurrences(of: "-", with: "–")
    }

    func carTitle(_ policy: DisplayPolicy) -> String? {
        guard var title = carName(policy) else { return nil }
        if let years = carYears(policy) { title += " · " + years }
        return title
    }

    func shownDetailLines(_ policy: DisplayPolicy) -> [String] {
        guard policy.strict else { return detailLines }
        guard passes(policy) else { return [] }
        var lines: [String] = []
        if detailsAllowed(policy) {
            if !generation.isEmpty {
                lines.append("GEN " + generation + (years.isEmpty ? "" : " // " + years))
            } else if !years.isEmpty {
                lines.append("YEARS " + years)
            }
        }
        if !trim.isEmpty { lines.append("TRIM " + trim) }
        if let spec, !spec.isEmpty, confirmed || confidence >= Self.detailThreshold { lines.append(spec.line) }
        return lines
    }
}

extension Track {

    func shownLabel(_ policy: DisplayPolicy) -> String? {
        policy.strict && !labelDominant ? nil : label
    }
}
