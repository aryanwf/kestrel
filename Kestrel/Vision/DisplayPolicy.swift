import Foundation
import CoreGraphics

/// What the HUD is allowed to show. Strict mode hides everything the app is not sure about; the tracker still uses
/// weak detections internally to keep tracks alive.
struct DisplayPolicy: Equatable {
    var strict = false
    /// Base confidence a track needs to be shown.
    var threshold: Float = 0.6
    var idThreshold = 0.75
    var ignoreTiny = true

    /// Consecutive confident detections before a box appears (about 0.1 s).
    static let minHits = 4
    /// A shown box stays until its confidence falls this far below the threshold.
    static let hysteresis: Float = 0.1
    /// Fraction of the dominant class a track needs to show its class name.
    static let labelDominance: Float = 0.7
    /// Share of recent samples that must agree for a colour or a signal state.
    static let voteAgreement = 0.7
    /// Seconds a box without a new detection stays visible in strict mode.
    static let fadeSeconds = 0.2

    static var current: DisplayPolicy {
        DisplayPolicy(
            strict: Settings.strictDisplay,
            threshold: Float(Settings.displayThreshold),
            idThreshold: Settings.vehicleIDThreshold,
            ignoreTiny: Settings.ignoreTiny
        )
    }

    /// Per-category threshold: signals and signs slightly stricter, other objects stricter still.
    func threshold(for category: TrackCategory) -> Float {
        switch category {
        case .sig, .sgn: return min(threshold + 0.05, 0.95)
        case .obj: return min(threshold + 0.10, 0.95)
        case .veh, .ped, .cyc, .anm: return threshold
        }
    }

    /// Smallest box area (fraction of the frame) worth showing, 0 when tiny boxes are allowed.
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

    /// Whether a vote count is decisive: at least `minVotes` samples and a clear majority for the winner.
    static func decisive(best: Int, total: Int, minVotes: Int) -> Bool {
        total >= minVotes && Double(best) >= voteAgreement * Double(total)
    }
}

// MARK: - Vehicle ID in strict mode

extension VehicleIntel {
    /// Generation, years and spec need their own evidence this strong (or a confirmed ID).
    static let detailThreshold = 0.85

    /// Make and model are good enough to show.
    func passes(_ policy: DisplayPolicy) -> Bool {
        guard policy.strict else { return state == .resolved || state == .partial }
        return stage.rawValue >= VehicleStage.model.rawValue && confidence >= policy.idThreshold
    }

    private func detailsAllowed(_ policy: DisplayPolicy) -> Bool {
        !policy.strict || confirmed || generationConfidence >= Self.detailThreshold
    }

    /// The short line under a vehicle box; nil when nothing should be shown.
    func shownBoxLine(_ policy: DisplayPolicy) -> String? {
        guard policy.strict else { return boxLine }
        guard passes(policy) else { return nil }
        if confirmed { return boxLine }
        var line = "\(make) \(model)"
        if detailsAllowed(policy), !years.isEmpty { line += " // " + years }
        return line
    }

    /// Text for the panel and the lock tag. In strict mode only a locked target gets `UNRESOLVED` / `ID PENDING`.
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

    /// `Toyota Camry` for the screen; nil until make and model are good enough to show.
    func carName(_ policy: DisplayPolicy) -> String? {
        guard passes(policy), !make.isEmpty else { return nil }
        let name = CarName.make(make)
        return model.isEmpty ? name + "?" : name + " " + CarName.model(model)
    }

    /// `2018–24` when the generation is known well enough.
    func carYears(_ policy: DisplayPolicy) -> String? {
        guard passes(policy), detailsAllowed(policy), !years.isEmpty else { return nil }
        return years.replacingOccurrences(of: "-", with: "–")
    }

    /// `Toyota Camry · 2018–24` for the second line of a box.
    func carTitle(_ policy: DisplayPolicy) -> String? {
        guard var title = carName(policy) else { return nil }
        if let years = carYears(policy) { title += " · " + years }
        return title
    }

    /// Generation, trim and spec lines. Strict mode never shows `ALT:` lines.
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
    /// Class name for the tab; nil when the class vote is split and strict mode wants the category only.
    func shownLabel(_ policy: DisplayPolicy) -> String? {
        policy.strict && !labelDominant ? nil : label
    }
}
