import Foundation
import CoreVideo
import Vision

/// Appearance embeddings (Vision feature prints) of object crops, used to re-identify tracks.
enum FeaturePrint {
    /// Smaller is more similar. Nil if the two prints are not comparable.
    static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
        var d: Float = 0
        do {
            try a.computeDistance(&d, to: b)
        } catch {
            return nil
        }
        return d
    }

    /// Synchronous: embeds the part of `buffer` inside `rect` (normalized, top-left origin, 8% padding). Takes a few
    /// milliseconds, so call it off the camera and analysis queues, or use `FeaturePrintService`.
    static func compute(buffer: CVPixelBuffer, rect: CGRect) -> VNFeaturePrintObservation? {
        let padded = rect.insetBy(dx: -rect.width * 0.08, dy: -rect.height * 0.08)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard padded.width > 0.01, padded.height > 0.01 else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        // Vision regions use a bottom-left origin.
        request.regionOfInterest = CGRect(x: padded.minX, y: 1 - padded.maxY, width: padded.width, height: padded.height)
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        return (request.results as? [VNFeaturePrintObservation])?.first
    }
}

/// Runs feature prints one at a time on a utility queue. A request is refused while two are waiting, so this never
/// piles up work behind the detector.
final class FeaturePrintService {
    static let shared = FeaturePrintService()

    private let queue = DispatchQueue(label: "kestrel.featureprint", qos: .utility)
    private let lock = NSLock()
    private var pending = 0

    /// Returns false (and never calls `completion`) when two jobs are already waiting. `completion` runs on the service queue.
    @discardableResult
    func submit(buffer: CVPixelBuffer, rect: CGRect, completion: @escaping (VNFeaturePrintObservation?) -> Void) -> Bool {
        lock.lock()
        if pending >= 2 {
            lock.unlock()
            return false
        }
        pending += 1
        lock.unlock()
        queue.async { [self] in
            let result = FeaturePrint.compute(buffer: buffer, rect: rect)
            lock.lock()
            pending -= 1
            lock.unlock()
            completion(result)
        }
        return true
    }
}
