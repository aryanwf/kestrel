import Foundation
import CoreML
import Vision
import CoreVideo

/// Runs the plate detector on a square region around one vehicle. Never reads plate text.
/// `detect` is not thread-safe: call it from one queue only (the ANE scheduler's). The status properties can be read anywhere.
final class PlateFinder {
    private(set) var loadError: String?
    /// Set when the model returns an observation type we do not understand.
    var formatProblem: String? {
        problemLock.lock()
        defer { problemLock.unlock() }
        return _formatProblem
    }

    private var _formatProblem: String?
    private let problemLock = NSLock()

    private var request: VNCoreMLRequest?

    init(modelName: String = "PlateDetector") {
        guard let url = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc", subdirectory: "Models") else {
            loadError = "Plate model missing"
            return
        }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            let model = try MLModel(contentsOf: url, configuration: config)
            let request = VNCoreMLRequest(model: try VNCoreMLModel(for: model))
            request.imageCropAndScaleOption = .scaleFill
            self.request = request
        } catch {
            loadError = "Plate model failed to load"
        }
    }

    var isAvailable: Bool { request != nil }

    /// Best plate inside `vehicle` (normalized, top-left origin). Result is in full-frame normalized top-left coordinates.
    func detect(in buffer: CVPixelBuffer, vehicle: CGRect) -> (rect: CGRect, confidence: Float)? {
        guard let request else { return nil }
        let W = CGFloat(CVPixelBufferGetWidth(buffer))
        let H = CGFloat(CVPixelBufferGetHeight(buffer))

        // Square region in pixels around the vehicle, so scaleFill does not distort the image.
        let side = min(max(vehicle.width * W, vehicle.height * H) * 1.1, min(W, H))
        var ox = vehicle.midX * W - side / 2
        var oy = vehicle.midY * H - side / 2
        ox = min(max(0, ox), W - side)
        oy = min(max(0, oy), H - side)
        // Vision ROI: normalized, bottom-left origin.
        let roi = CGRect(x: ox / W, y: 1 - (oy + side) / H, width: side / W, height: side / H)
        request.regionOfInterest = roi

        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let results = request.results, !results.isEmpty else { return nil }
        guard let observations = results as? [VNRecognizedObjectObservation] else {
            problemLock.lock()
            _formatProblem = "Plate model output not supported: \(type(of: results[0]))"
            problemLock.unlock()
            return nil
        }

        let area = vehicle.insetBy(dx: -vehicle.width * 0.05, dy: -vehicle.height * 0.05)
        var best: (rect: CGRect, confidence: Float)?
        for obs in observations {
            let conf = obs.labels.first?.confidence ?? obs.confidence
            guard conf >= 0.3 else { continue }
            let b = obs.boundingBox  // bottom-left origin

            // Boxes are normally relative to the region of interest. Fall back to full-frame
            // coordinates if that mapping lands outside the vehicle.
            let relative = CGRect(
                x: roi.minX + b.minX * roi.width,
                y: 1 - (roi.minY + b.maxY * roi.height),
                width: b.width * roi.width,
                height: b.height * roi.height
            )
            let absolute = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)

            for candidate in [relative, absolute] {
                guard area.contains(CGPoint(x: candidate.midX, y: candidate.midY)) else { continue }
                guard candidate.width < vehicle.width * 0.8 else { continue }
                let aspect = (candidate.width * W) / max(1, candidate.height * H)
                guard aspect > 1.2 && aspect < 9 else { continue }
                if best == nil || conf > best!.confidence {
                    best = (candidate, conf)
                }
                break
            }
        }
        return best
    }
}
