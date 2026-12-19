import Foundation
import CoreML
import Vision
import CoreGraphics
import QuartzCore

struct CarLabel: Hashable {
    let raw: String

    let make: String
    let model: String

    let generation: String
    let yearStart: Int?
    let yearEnd: Int?

    var years: String? { CarLabel.formatYears(yearStart, yearEnd) }
    var modelKey: String { make + "|" + model }

    static func formatYears(_ start: Int?, _ end: Int?) -> String? {
        guard let start else { return nil }
        guard let end, end != start else { return String(start) }
        let tail = end % 100
        return "\(start)-\(tail < 10 ? "0" : "")\(tail)"
    }

    static func parse(_ raw: String) -> CarLabel? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var parts: [String] = []
        for separator in ["|", "/", "__", ","] {
            let split = text.components(separatedBy: separator)
            if split.count >= 2 {
                parts = split
                break
            }
        }
        if parts.isEmpty {
            let words = text.split(separator: " ", maxSplits: 1).map(String.init)
            guard words.count == 2 else { return nil }
            parts = words
        }
        let tokens = parts.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "_", with: " ") }
        guard tokens.count >= 2, !tokens[0].isEmpty, !tokens[1].isEmpty else { return nil }

        var generation = ""
        var years: (Int?, Int?) = (nil, nil)
        if tokens.count >= 4 {
            generation = tokens[2]
            years = parseYears(tokens[3])
            if years.0 == nil, parseYears(generation).0 != nil {
                years = parseYears(generation)
                generation = ""
            }
        } else if tokens.count == 3 {
            let alt = parseYears(tokens[2])
            if alt.0 != nil {
                years = alt
            } else {
                generation = tokens[2]
            }
        }
        let make = BadgeTable.normalizeMake(tokens[0])
        return CarLabel(raw: raw, make: make, model: tokens[1].uppercased(), generation: generation.uppercased(),
                        yearStart: years.0, yearEnd: years.1)
    }

    static func parseYears(_ text: String) -> (Int?, Int?) {
        var runs: [String] = []
        var current = ""
        for ch in text {
            if ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                runs.append(current)
                current = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        guard let first = runs.first, first.count == 4, let start = Int(first), (1900...2100).contains(start) else { return (nil, nil) }
        guard runs.count >= 2, let second = Int(runs[1]) else { return (start, start) }
        var end = second
        if runs[1].count <= 2 {
            end = (start / 100) * 100 + second
            if end < start { end += 100 }
        }
        guard end >= start, end <= 2100 else { return (start, start) }
        return (start, end)
    }
}

struct ClassifierPrediction: Equatable {
    let label: CarLabel
    let probability: Float

    var score: Float = 0
}

protocol CarClassifying: AnyObject {
    var isAvailable: Bool { get }
    func classify(_ image: CGImage) -> [String: Float]?
}

final class CarClassifierService: CarClassifying, @unchecked Sendable {
    static let shared = CarClassifierService()
    static let modelName = "CarClassifier"

    static var isInstalled: Bool { modelURL != nil }

    private static var modelURL: URL? {
        Bundle.main.url(forResource: modelName, withExtension: "mlmodelc", subdirectory: "Models")
            ?? Bundle.main.url(forResource: modelName, withExtension: "mlmodelc")
    }

    private var model: VNCoreMLModel?
    private var indexLabels: [String] = []
    private var option: VNImageCropAndScaleOption = .scaleFill
    private let parseLock = NSLock()
    private var parsed: [String: CarLabel?] = [:]

    var isAvailable: Bool { model != nil }

    private init() {
        guard let url = Self.modelURL else { return }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let ml = try? MLModel(contentsOf: url, configuration: config),
              let vn = try? VNCoreMLModel(for: ml) else { return }
        model = vn
        outputName = inspect(ml, name: Self.modelName, wantedOutput: "logits").output
        loadLabels()
    }

    private var outputName: String?

    var classLabels: [String] { indexLabels }

    func logScores(_ image: CGImage) -> [Float]? {
        guard let model else { return nil }
        let start = CACurrentMediaTime()
        guard let raw = runScores(model, outputName: outputName ?? "logits", image: image), raw.count > 1 else { return nil }
        CarIDDebug.shared.record(classifierMs: (CACurrentMediaTime() - start) * 1000)
        return CarMath.logSoftmax(raw)
    }

    private func loadLabels() {
        let url = Bundle.main.url(forResource: "CarClassifier.labels", withExtension: "json", subdirectory: "Models")
            ?? Bundle.main.url(forResource: "CarClassifier.labels", withExtension: "json")
        guard let url, let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) else { return }
        if let array = json as? [String] {
            indexLabels = array
        } else if let object = json as? [String: Any] {
            indexLabels = (object["labels"] as? [String]) ?? (object["classes"] as? [String]) ?? []
            switch (object["preprocess"] as? String)?.lowercased() {
            case "fit", "letterbox": option = .scaleFit
            case "center", "crop": option = .centerCrop
            default: option = .scaleFill
            }
        }
    }

    func label(for raw: String) -> CarLabel? {
        parseLock.lock()
        defer { parseLock.unlock() }
        if let known = parsed[raw] { return known }
        let value = CarLabel.parse(raw)
        parsed.updateValue(value, forKey: raw)
        return value
    }

    func classify(_ image: CGImage) -> [String: Float]? {
        guard let model else { return nil }
        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = option
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let results = request.results, !results.isEmpty else { return nil }

        if let classes = results as? [VNClassificationObservation] {
            var out: [String: Float] = [:]
            for item in classes.sorted(by: { $0.confidence > $1.confidence }).prefix(40) {
                out[item.identifier] = item.confidence
            }
            return out
        }
        if let features = results as? [VNCoreMLFeatureValueObservation],
           let array = features.compactMap({ $0.featureValue.multiArrayValue }).first {
            let count = array.count
            guard count > 1, count == indexLabels.count else { return nil }
            var values = [Float](repeating: 0, count: count)
            for i in 0..<count { values[i] = array[i].floatValue }
            let sum = values.reduce(0, +)
            if values.contains(where: { $0 < 0 || $0 > 1 }) || abs(sum - 1) > 0.05 {
                let peak = values.max() ?? 0
                var total: Float = 0
                for i in 0..<count {
                    values[i] = expf(values[i] - peak)
                    total += values[i]
                }
                if total > 0 { for i in 0..<count { values[i] /= total } }
            }
            var out: [String: Float] = [:]
            for i in values.indices.sorted(by: { values[$0] > values[$1] }).prefix(40) {
                out[indexLabels[i]] = values[i]
            }
            return out
        }
        return nil
    }

    func average(_ perShot: [[String: Float]], top k: Int = 8) -> [ClassifierPrediction] {
        guard !perShot.isEmpty else { return [] }
        var sums: [String: Float] = [:]
        for shot in perShot {
            for (label, p) in shot { sums[label, default: 0] += p }
        }
        let n = Float(perShot.count)
        var out: [ClassifierPrediction] = []
        for (raw, total) in sums.sorted(by: { $0.value > $1.value }) {
            guard let label = label(for: raw) else { continue }
            out.append(ClassifierPrediction(label: label, probability: total / n))
            if out.count >= k { break }
        }
        return out
    }
}
