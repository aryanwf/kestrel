import Foundation
import CoreML
import Vision
import QuartzCore

/// Runs the Core ML object detector (embedded NMS) on camera frames with Vision.
/// Frames that arrive while a request is still running are dropped.
final class Detector {
    var onResult: ((DetectionResult) -> Void)?
    private(set) var loadError: String?

    private let queue = DispatchQueue(label: "kestrel.detector", qos: .userInteractive)
    private let lock = NSLock()
    private var busy = false
    private var request: VNCoreMLRequest?

    init(modelName: String = "ObjectDetector") {
        guard let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc", subdirectory: "Models") else {
            loadError = "MODEL MISSING: \(modelName).mlmodelc"
            return
        }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            let mlModel = try MLModel(contentsOf: url, configuration: config)
            let vnModel = try VNCoreMLModel(for: mlModel)
            let request = VNCoreMLRequest(model: vnModel)
            request.imageCropAndScaleOption = .scaleFill
            self.request = request
        } catch {
            loadError = "MODEL LOAD FAILED: \(error.localizedDescription)"
        }
    }

    /// Like `onResult`, but also hands over the frame and its capture-side timestamp (CACurrentMediaTime clock).
    var onFrame: ((DetectionResult, CVPixelBuffer, Double) -> Void)?

    func process(_ buffer: CVPixelBuffer, time: Double = CACurrentMediaTime()) {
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

            let start = CACurrentMediaTime()
            let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
            do {
                try handler.perform([request])
            } catch {
                return
            }
            let ms = (CACurrentMediaTime() - start) * 1000

            let observations = (request.results as? [VNRecognizedObjectObservation]) ?? []
            let detections = observations.compactMap { obs -> Detection? in
                guard let top = obs.labels.first else { return nil }
                let box = obs.boundingBox  // normalized, bottom-left origin
                let rect = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                return Detection(id: UUID(), label: top.identifier, confidence: top.confidence, rect: rect)
            }
            let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            let result = DetectionResult(detections: detections, frameSize: size, inferenceMs: ms)
            onResult?(result)
            onFrame?(result, buffer, time)
        }
    }
}
