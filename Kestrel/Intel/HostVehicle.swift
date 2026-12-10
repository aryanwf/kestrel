import SwiftUI
import Foundation

// MARK: - Model

/// One Gemini answer about the car the phone is sitting in.
struct HostGuess: Decodable {
    let make: String?
    let model: String?
    let generation: String?
    let clues: [String]?
    let confidence: Double?
}

struct HostClue: Equatable, Identifiable {
    let id = UUID()
    /// For example `PISTOL-GRIP 8-SPD SHIFTER`.
    let text: String
    /// Seconds since host mode started.
    let time: Double
}

/// What the HUD panel shows.
struct HostVehicleState: Equatable {
    var clues: [HostClue] = []
    /// `DODGE CHALLENGER`, empty until something is known.
    var name = ""
    var generation = ""
    /// 0 to 1.
    var confidence: Double = 0
    var confirmed = false
    /// Number of answers received.
    var answers = 0
    /// The latest answer came from the on-device model.
    var onDevice = false
}

/// Accumulates evidence from repeated answers: a confidence-weighted vote over the last `window` answers.
/// Pure value logic, no UI or network.
struct HostEvidence {
    private struct Answer {
        let key: String
        let make: String
        let model: String
        let generation: String
        let confidence: Double
    }

    static let window = 8
    static let maxClues = 24
    static let confirmSupporters = 3
    static let confirmAgreement = 0.6
    static let confirmConfidence = 0.75

    private var answers: [Answer] = []
    private var clues: [HostClue] = []
    private var received = 0
    private(set) var confirmed = false

    /// Adds one answer. `elapsed` is the time since host mode started.
    mutating func add(_ guess: HostGuess, elapsed: Double) -> HostVehicleState {
        received += 1
        for raw in guess.clues ?? [] {
            let text = Self.cleanClue(raw)
            let key = BadgeTable.strip(text)
            guard !key.isEmpty, clues.count < Self.maxClues, !clues.contains(where: { BadgeTable.strip($0.text) == key }) else { continue }
            clues.append(HostClue(text: text, time: elapsed))
        }

        let confidence = min(max(guess.confidence ?? 0, 0), 1)
        let make = BadgeTable.normalizeMake(Self.clean(guess.make))
        let model = Self.clean(guess.model).uppercased()
        if !make.isEmpty, confidence >= 0.15 {
            let key = BadgeTable.strip(make) + "|" + BadgeTable.strip(model)
            answers.append(Answer(key: key, make: make, model: model, generation: Self.clean(guess.generation), confidence: confidence))
            if answers.count > Self.window { answers.removeFirst(answers.count - Self.window) }
        }
        let next = state()
        confirmed = next.confirmed
        return next
    }

    func state() -> HostVehicleState {
        var out = HostVehicleState()
        out.clues = clues
        out.answers = received
        guard !answers.isEmpty else { return out }

        var weights: [String: Double] = [:]
        for a in answers { weights[a.key, default: 0] += a.confidence }
        guard let top = weights.max(by: { $0.value < $1.value }) else { return out }
        let total = weights.values.reduce(0, +)
        let supporters = answers.filter { $0.key == top.key }

        let agreement = total > 0 ? top.value / total : 0
        let average = top.value / Double(supporters.count)
        let evidence = min(1, Double(supporters.count) / Double(Self.confirmSupporters))
        let confidence = average * agreement * (0.4 + 0.6 * evidence)

        if let last = supporters.last {
            out.name = "\(last.make) \(last.model)".trimmingCharacters(in: .whitespaces)
        }
        out.generation = supporters.filter { !$0.generation.isEmpty }.max(by: { $0.confidence < $1.confidence })?.generation ?? ""
        out.confidence = confidence
        out.confirmed = Self.passes(supporters: supporters.count, agreement: agreement, confidence: confidence, wasConfirmed: confirmed)
        return out
    }

    private static func passes(supporters: Int, agreement: Double, confidence: Double, wasConfirmed: Bool) -> Bool {
        if wasConfirmed { return agreement >= 0.5 && confidence >= 0.6 }
        return supporters >= confirmSupporters && agreement >= confirmAgreement && confidence >= confirmConfidence
    }

    private static func clean(_ text: String?) -> String {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "unknown", "n/a", "none", "null", "unsure", "?": return ""
        default: return value
        }
    }

    private static func cleanClue(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().prefix(34))
    }
}

// MARK: - Panel

/// Reel 1 `HOST VEHICLE` panel: growing clue list, top match, confidence bar, profile.
struct HostVehiclePanel: View {
    @ObservedObject var intel: IntelService
    let landscape: Bool
    @AppStorage(SettingsKey.hostVehicleMode) private var enabled = false

    var body: some View {
        if enabled { content(intel.host) }
    }

    /// Strict mode hides the top match until its confidence passes the vehicle ID threshold.
    private func shownName(_ state: HostVehicleState) -> String {
        let policy = DisplayPolicy.current
        return policy.strict && state.confidence < policy.idThreshold ? "" : state.name
    }

    private var statusWord: String {
        if intel.host.confirmed, !shownName(intel.host).isEmpty { return "CONFIRMED" }
        if intel.host.answers == 0, !OnDeviceVehicleID.isAvailable {
            if intel.intelStatus.hasSuffix("NO KEY") { return "NO KEY" }
            if intel.intelStatus.hasSuffix("OFFLINE") { return "OFFLINE" }
        }
        return "ANALYSING"
    }

    private func content(_ state: HostVehicleState) -> some View {
        let rows = state.clues.suffix(landscape ? 3 : 5)
        let accent = state.confirmed ? HUDStyle.green : HUDStyle.red
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                HUDStyle.text("HOST VEHICLE // \(statusWord)", size: HUDStyle.sizeSmall, weight: .bold, colour: HUDStyle.red)
                Spacer(minLength: 6)
                HUDStyle.text(state.confirmed ? "MATCH" : (state.onDevice ? "ON-DEVICE" : "ID IN PROGRESS"), size: HUDStyle.sizeTiny,
                              colour: state.confirmed ? HUDStyle.green : HUDStyle.amber)
            }
            .lineLimit(1)

            VStack(alignment: .leading, spacing: 2) {
                if rows.isEmpty {
                    HUDStyle.text("SCANNING INTERIOR...", size: HUDStyle.sizeSmall, colour: HUDStyle.fgFaint)
                }
                ForEach(Array(rows)) { clue in
                    HStack(spacing: 6) {
                        HUDStyle.text("\u{2713}", size: HUDStyle.sizeSmall, weight: .bold, colour: HUDStyle.red)
                        HUDStyle.text(clue.text, size: HUDStyle.sizeSmall)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                        Spacer(minLength: 4)
                        HUDStyle.text(Format.track(clue.time), size: HUDStyle.sizeTiny, colour: HUDStyle.fgDim)
                    }
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                HUDStyle.text("TOP MATCH", size: HUDStyle.sizeSmall, colour: HUDStyle.fgDim)
                HUDStyle.text(shownName(state).isEmpty ? "--" : "\(shownName(state)) // \(state.confirmed ? "CONFIRMED" : "ANALYSING")",
                              size: HUDStyle.sizeSmall + 1, weight: .bold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }

            HStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().stroke(accent, lineWidth: HUDStyle.line)
                        Rectangle()
                            .fill(accent)
                            .frame(width: max(0, geo.size.width * CGFloat(state.confidence)))
                            .padding(1.5)
                    }
                }
                .frame(height: 7)
                HUDStyle.text("CONF \(String(format: "%.2f", state.confidence))", size: HUDStyle.sizeSmall)
                    .frame(width: 66, alignment: .trailing)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                HUDStyle.text("PROFILE", size: HUDStyle.sizeSmall, colour: HUDStyle.fgDim)
                if state.confirmed, !state.generation.isEmpty {
                    HUDStyle.text(state.generation.uppercased(), size: HUDStyle.sizeSmall, weight: .semibold)
                } else {
                    HUDStyle.text("AWAITING CONFIRMATION", size: HUDStyle.sizeSmall, colour: HUDStyle.fgFaint)
                }
            }
            .lineLimit(1)
        }
        .padding(6)
        .frame(maxWidth: landscape ? 330 : .infinity, alignment: .leading)
        .background(HUDStyle.redPanel)
        .overlay(Rectangle().stroke(HUDStyle.red, lineWidth: HUDStyle.line))
        .allowsHitTesting(false)
    }
}
