import Foundation
import CoreML
import Vision
import QuartzCore

final class Detector: @unchecked Sendable {
    var onResult: ((DetectionResult) -> Void)?
    private(set) var loadError: String?

    var reportsToScheduler = true

    var onError: ((String) -> Void)?
    private var failures = 0

    static let minConfidence = 0.1

    private let queue = DispatchQueue(label: "kestrel.detector", qos: .userInteractive)
    private let lock = NSLock()
    private var busy = false
    private var request: VNCoreMLRequest?

    init(modelName: String = "ObjectDetector") {
        guard let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc", subdirectory: "Models") else {
            loadError = "Detection model missing (\(modelName).mlmodelc)"
            return
        }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            let mlModel = try MLModel(contentsOf: url, configuration: config)
            let vnModel = try VNCoreMLModel(for: mlModel)

            let inputs = mlModel.modelDescription.inputDescriptionsByName
            if inputs["confidenceThreshold"] != nil,
               let provider = try? MLDictionaryFeatureProvider(dictionary: ["confidenceThreshold": Detector.minConfidence]) {
                vnModel.featureProvider = provider
            }
            let request = VNCoreMLRequest(model: vnModel)
            request.imageCropAndScaleOption = .scaleFill
            self.request = request
        } catch {
            loadError = "Detection model failed to load: \(error.localizedDescription)"
        }
    }

    var onFrame: ((DetectionResult, CVPixelBuffer, Double) -> Void)?

    func process(_ buffer: CVPixelBuffer, time: Double = CACurrentMediaTime(), captureTime: Double = 0) {
        guard let request else { return }

        lock.lock()
        if busy {
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()

        queue.async { [self] in
            defer {
                lock.lock()
                busy = false
                lock.unlock()
            }

            if reportsToScheduler { ANEScheduler.shared.detectorBegan() }
            let token = PerfStats.shared.begin(.detector)
            let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
            var failure: String?
            do {
                try handler.perform([request])
            } catch {
                failure = error.localizedDescription
            }
            let ms = PerfStats.shared.end(token)
            if reportsToScheduler { ANEScheduler.shared.detectorEnded() }
            if let failure {
                failures += 1
                if failures == 5 { onError?(failure) }
                return
            }
            failures = 0

            let observations = (request.results as? [VNRecognizedObjectObservation]) ?? []
            let detections = observations.compactMap { obs -> Detection? in
                guard let top = obs.labels.first else { return nil }
                let box = obs.boundingBox
                let rect = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                return Detection(id: UUID(), label: top.identifier, confidence: top.confidence, rect: rect)
            }
            let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            let result = DetectionResult(detections: detections, frameSize: size, inferenceMs: ms, captureTime: captureTime)
            onResult?(result)
            onFrame?(result, buffer, time)
        }
    }
}
