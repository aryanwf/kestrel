import Foundation
import CoreML
import Vision
import CoreGraphics
import QuartzCore
import os

let carLog = Logger(subsystem: "app.kestrel", category: "carid")

// MARK: - Core ML helpers

extension MLMultiArray {
    /// All values as Float, whatever the storage type.
    func floatValues() -> [Float] {
        let n = count
        var out = [Float](repeating: 0, count: n)
        let flat = (strides.last?.intValue ?? 1) == 1
        if flat {
            switch dataType {
            case .float32:
                let p = dataPointer.bindMemory(to: Float.self, capacity: n)
                for i in 0..<n { out[i] = p[i] }
                return out
            case .double:
                let p = dataPointer.bindMemory(to: Double.self, capacity: n)
                for i in 0..<n { out[i] = Float(p[i]) }
                return out
            case .float16:
                let p = dataPointer.bindMemory(to: Float16.self, capacity: n)
                for i in 0..<n { out[i] = Float(p[i]) }
                return out
            default: break
            }
        }
        for i in 0..<n { out[i] = self[i].floatValue }
        return out
    }
}

enum CarMath {
    /// log_softmax over `x`; the `excluding` index is left out (set to -infinity).
    static func logSoftmax(_ x: [Float], excluding: Int? = nil) -> [Float] {
        var peak = -Float.infinity
        for (i, v) in x.enumerated() where i != excluding && v > peak { peak = v }
        guard peak.isFinite else { return x }
        var total: Float = 0
        for (i, v) in x.enumerated() where i != excluding { total += expf(v - peak) }
        let logTotal = logf(total) + peak
        var out = [Float](repeating: -.infinity, count: x.count)
        for (i, v) in x.enumerated() where i != excluding { out[i] = v - logTotal }
        return out
    }

    static func top(_ x: [Float], k: Int, excluding: Int?) -> [Int] {
        let order = x.indices.filter { $0 != excluding && x[$0].isFinite }.sorted { x[$0] > x[$1] }
        return Array(order.prefix(k))
    }

    /// Mean of equally long vectors (vectors of another length are skipped).
    static func mean(_ vectors: [[Float]]) -> [Float]? {
        guard let first = vectors.first else { return nil }
        let same = vectors.filter { $0.count == first.count }
        var out = [Float](repeating: 0, count: first.count)
        for v in same { for i in 0..<out.count { out[i] += v[i] } }
        let n = Float(same.count)
        for i in 0..<out.count { out[i] /= n }
        return out
    }
}

/// Runs one image through a Vision-wrapped Core ML model (`scaleFill`) and returns its multi-array output.
func runScores(_ model: VNCoreMLModel, outputName: String?, image: CGImage) -> [Float]? {
    let request = VNCoreMLRequest(model: model)
    request.imageCropAndScaleOption = .scaleFill
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do { try handler.perform([request]) } catch { return nil }
    guard let features = request.results as? [VNCoreMLFeatureValueObservation] else { return nil }
    let match = features.first(where: { $0.featureName == outputName }) ?? features.first(where: { $0.featureValue.multiArrayValue != nil })
    return match?.featureValue.multiArrayValue?.floatValues()
}

/// Looks at the compiled model: the first image input and the output to read. Logs anything unexpected.
func inspect(_ ml: MLModel, name: String, wantedOutput: String) -> (ok: Bool, output: String?) {
    let description = ml.modelDescription
    let inputs = description.inputDescriptionsByName
    let outputs = description.outputDescriptionsByName
    carLog.info("\(name, privacy: .public) inputs \(inputs.keys.sorted().joined(separator: ","), privacy: .public) outputs \(outputs.keys.sorted().joined(separator: ","), privacy: .public)")
    let imageInputs = inputs.filter { $0.value.type == .image }
    guard !imageInputs.isEmpty else {
        carLog.error("\(name, privacy: .public): no image input, disabled")
        return (false, nil)
    }
    if imageInputs.keys.contains("image") == false {
        carLog.notice("\(name, privacy: .public): image input is \(imageInputs.keys.first ?? "?", privacy: .public), expected image")
    }
    var output = outputs[wantedOutput]?.type == .multiArray ? wantedOutput : nil
    if output == nil {
        output = outputs.first(where: { $0.value.type == .multiArray })?.key
        carLog.notice("\(name, privacy: .public): output \(wantedOutput, privacy: .public) not found, using \(output ?? "none", privacy: .public)")
    }
    return (output != nil, output)
}

// MARK: - Reranker

/// Parameters of the fusion policy, read from `CarReranker.labels.json`.
struct CarFusionParams {
    var weight: Float = 0.25
    var topK = 5
    var openSetMargin: Float = 3.0
    var autovisionCount = 897
    var backgroundIndex = 896
}

/// Runs `Models/CarReranker.mlmodelc` (MobileCLIP2-S3 image encoder, baked text embeddings and adapter) when it is in
/// the app bundle; does nothing otherwise. Input `image` 256x256 (scale handled by the model), output `scores`
/// [1, 1652] (not probabilities).
final class CarRerankerService {
    static let shared = CarRerankerService()
    static let modelName = "CarReranker"

    private var model: VNCoreMLModel?
    private var outputName: String?
    private(set) var labels: [String] = []
    private(set) var params = CarFusionParams()

    var isAvailable: Bool { model != nil && labels.count > params.backgroundIndex }

    private init() {
        guard let url = Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc", subdirectory: "Models")
                ?? Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc") else { return }
        loadLabels()
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let ml = try? MLModel(contentsOf: url, configuration: config) else {
            carLog.error("CarReranker failed to load")
            return
        }
        let info = inspect(ml, name: Self.modelName, wantedOutput: "scores")
        guard info.ok, let vn = try? VNCoreMLModel(for: ml) else { return }
        outputName = info.output
        model = vn
        if labels.count <= params.backgroundIndex {
            carLog.error("CarReranker labels missing or short (\(self.labels.count)), reranker disabled")
        }
    }

    private func loadLabels() {
        let url = Bundle.main.url(forResource: "CarReranker.labels", withExtension: "json", subdirectory: "Models")
            ?? Bundle.main.url(forResource: "CarReranker.labels", withExtension: "json")
        guard let url, let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        labels = (object["labels"] as? [String]) ?? []
        func number(_ key: String) -> Float? { (object[key] as? NSNumber)?.floatValue }
        if let v = number("rerank_weight") { params.weight = v }
        if let v = number("rerank_top_k") { params.topK = max(1, Int(v)) }
        if let v = number("open_set_min_margin") { params.openSetMargin = v }
        if let v = number("autovision_count") { params.autovisionCount = Int(v) }
        if let v = number("background_index") { params.backgroundIndex = Int(v) }
    }

    /// log_softmax of the scores with the background class removed. Nil when the model is not usable.
    func logScores(_ image: CGImage) -> [Float]? {
        guard isAvailable, let model else { return nil }
        let start = CACurrentMediaTime()
        guard let raw = runScores(model, outputName: outputName, image: image) else { return nil }
        guard raw.count == labels.count else {
            carLog.error("CarReranker output has \(raw.count) scores, labels have \(self.labels.count)")
            return nil
        }
        CarIDDebug.shared.record(rerankerMs: (CACurrentMediaTime() - start) * 1000)
        return CarMath.logSoftmax(raw, excluding: params.backgroundIndex)
    }
}

// MARK: - Fusion

enum CarFusion {
    /// `logA`: log_softmax of the classifier logits per crop, `logS`: reranker `logScores` per crop. Either may be empty.
    /// Candidates are the top-k of each model (background excluded); both present: f = s + weight * a for classifier
    /// labels, f = s - margin for the extra labels. Probabilities are a softmax over the candidate f values.
    static func fuse(logA: [[Float]], logS: [[Float]], labels: [String], params p: CarFusionParams, top n: Int = 8) -> [ClassifierPrediction] {
        let a = logA.isEmpty ? nil : CarMath.mean(logA)
        let s = logS.isEmpty ? nil : CarMath.mean(logS)
        let bg = p.backgroundIndex
        var candidates = Set<Int>()
        if let a { candidates.formUnion(CarMath.top(a, k: p.topK, excluding: bg)) }
        if let s { candidates.formUnion(CarMath.top(s, k: p.topK, excluding: bg)) }
        var f: [Int: Float] = [:]
        for i in candidates where i < labels.count {
            if let a, let s {
                f[i] = i < p.autovisionCount ? s[i] + p.weight * a[i] : s[i] - p.openSetMargin
            } else if let s {
                f[i] = s[i]
            } else if let a {
                f[i] = a[i]
            }
        }
        guard !f.isEmpty else { return [] }
        var prob: [Int: Float] = [:]
        if a != nil && s != nil {
            let peak = f.values.max() ?? 0
            let total = f.values.reduce(0) { $0 + expf($1 - peak) }
            for (i, v) in f { prob[i] = expf(v - peak) / total }
        } else {
            for (i, v) in f { prob[i] = expf(v) }
        }
        var out: [ClassifierPrediction] = []
        for (i, _) in f.sorted(by: { $0.value > $1.value }) {
            guard let label = CarClassifierService.shared.label(for: labels[i]) else { continue }
            out.append(ClassifierPrediction(label: label, probability: prob[i] ?? 0, score: f[i] ?? 0))
            if out.count >= n { break }
        }
        return out
    }
}

// MARK: - Debug readout

/// Latest on-device result and timings for the tracker debug footer.
final class CarIDDebug {
    static let shared = CarIDDebug()
    private let lock = NSLock()
    private var classifierMs = 0.0
    private var rerankerMs = 0.0
    private var top: [ClassifierPrediction] = []
    private var fused = false

    func record(classifierMs ms: Double) {
        lock.lock()
        classifierMs = classifierMs == 0 ? ms : classifierMs * 0.8 + ms * 0.2
        lock.unlock()
    }

    func record(rerankerMs ms: Double) {
        lock.lock()
        rerankerMs = rerankerMs == 0 ? ms : rerankerMs * 0.8 + ms * 0.2
        lock.unlock()
    }

    func record(top predictions: [ClassifierPrediction], fused isFused: Bool) {
        lock.lock()
        top = Array(predictions.prefix(3))
        fused = isFused
        lock.unlock()
    }

    func lines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let hasC = CarClassifierService.isInstalled
        let hasR = CarRerankerService.shared.isAvailable
        guard hasC || hasR else { return ["car id: no on-device model"] }
        var head = "car id \(fused ? "fused" : (hasR ? "reranker" : "classifier"))"
        if hasC { head += String(format: "  CLS %.0f ms", classifierMs) }
        if hasR { head += String(format: "  RR %.0f ms", rerankerMs) }
        var out = [head]
        for (i, p) in top.enumerated() {
            out.append(String(format: " %d. %@ %@  f %.2f  %d%%", i + 1, p.label.make, p.label.model, p.score, Int((p.probability * 100).rounded())))
        }
        return out
    }
}
