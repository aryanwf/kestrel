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

// MARK: - Card

/// Small card for host vehicle mode (Settings > Advanced, off by default): the car the phone is in, the latest clues.
struct HostVehicleCard: View {
    @ObservedObject var intel: IntelService
    @AppStorage(SettingsKey.hostVehicleMode) private var enabled = false

    var body: some View {
        if enabled { content(intel.host) }
    }

    /// Strict mode hides the top match until its confidence passes the vehicle ID threshold.
    private func shownName(_ state: HostVehicleState) -> String {
        let policy = DisplayPolicy.current
        return policy.strict && state.confidence < policy.idThreshold ? "" : CarName.full(state.name)
    }

    /// `STEERING WHEEL // DODGE BADGE` -> `Steering wheel: dodge badge`.
    private func clueText(_ clue: HostClue) -> String {
        let parts = clue.text.components(separatedBy: "//").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = parts.first else { return "" }
        let rest = parts.dropFirst().joined(separator: " ").lowercased()
        return DisplayText.sentence(first) + (rest.isEmpty ? "" : ": " + rest)
    }

    private func content(_ state: HostVehicleState) -> some View {
        let name = shownName(state)
        let clues = Array(state.clues.suffix(2))
        return VStack(alignment: .leading, spacing: 3) {
            Text("Your car")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(HUDStyle.fgDim)
            Text(name.isEmpty ? "Looking at the interior…" : name + (state.confirmed ? "" : "?"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if state.confirmed, !state.generation.isEmpty {
                Text(state.generation)
                    .font(HUDStyle.font(12))
                    .foregroundColor(HUDStyle.fgDim)
            }
            ForEach(clues) { clue in
                Text(clueText(clue))
                    .font(.system(size: 12))
                    .foregroundColor(HUDStyle.fgDim)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .frame(maxWidth: 340, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)
        .allowsHitTesting(false)
    }
}