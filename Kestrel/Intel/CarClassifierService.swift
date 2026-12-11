import Foundation
import CoreML
import Vision
import CoreGraphics
import QuartzCore

/// One class of the on-device car classifier, parsed from a label such as `toyota|camry|xv70|2018-2024`.
struct CarLabel: Hashable {
    let raw: String
    /// Upper case, `BadgeTable` spelling when known.
    let make: String
    let model: String
    /// Generation code such as `XV70`, may be empty.
    let generation: String
    let yearStart: Int?
    let yearEnd: Int?

    /// `2018-24`, `2018` or nil.
    var years: String? { CarLabel.formatYears(yearStart, yearEnd) }
    var modelKey: String { make + "|" + model }

    static func formatYears(_ start: Int?, _ end: Int?) -> String? {
        guard let start else { return nil }
        guard let end, end != start else { return String(start) }
        let tail = end % 100
        return "\(start)-\(tail < 10 ? "0" : "")\(tail)"
    }

    /// Tolerant parser: `|` first, then `/`, `__`, `,`. Returns nil when there is no usable make and model.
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
            // "Toyota Camry": first word is the make.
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

    /// `2018-2024`, `2018-24`, `2018`.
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
    /// Fused log score (debug readout only).
    var score: Float = 0
}

/// Anything that can classify a vehicle crop into `label -> probability`.
protocol CarClassifying: AnyObject {
    var isAvailable: Bool { get }
    func classify(_ image: CGImage) -> [String: Float]?
}

/// Runs `Models/CarClassifier.mlmodelc` when it is in the app bundle; does nothing otherwise.
///
/// Contract: image input (any size, the app sends a plain resize of the padded vehicle crop), a Core ML
/// classifier (class labels `make|model|generation|years`, probabilities out) or a plain MLMultiArray of
/// scores plus `Models/CarClassifier.labels.json`. See `labels.json` format below.
///
/// `CarClassifier.labels.json` (optional): either `["toyota|camry|xv70|2018-2024", ...]` (index = output index)
/// or `{"labels": [...], "preprocess": "stretch" | "fit" | "center"}`.
final class CarClassifierService: CarClassifying {
    static let shared = CarClassifierService()
    static let modelName = "CarClassifier"

    /// True when the model file is in the bundle (cheap, does not load it).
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

    /// Labels by output index (from `CarClassifier.labels.json`), empty when the file is missing.
    var classLabels: [String] { indexLabels }

    /// log_softmax of the `logits` output for one crop (input 0-255, normalisation is inside the model).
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

    /// Probabilities for the 40 most likely classes, keyed by raw label.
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

    /// Mean probability over several crops (missing classes count as 0), best first.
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
