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

/// Runs feature prints through the ANE scheduler (lowest priority, only in spare time before the next detector pass).
/// A request is refused while the scheduler already holds too many, so this never piles up work behind the detector.
final class FeaturePrintService {
    static let shared = FeaturePrintService()

    /// Longest a crop may wait. The job holds a camera buffer, so it must not wait long.
    private static let maxAge = 0.4

    /// Returns false (and never calls `completion` or `dropped`) when the scheduler refuses the job. `completion`
    /// runs on the scheduler queue. If the job expires or heat pauses it, `dropped` runs instead (default: `completion(nil)`).
    @discardableResult
    func submit(buffer: CVPixelBuffer, rect: CGRect, dropped: (() -> Void)? = nil,
                completion: @escaping (VNFeaturePrintObservation?) -> Void) -> Bool {
        ANEScheduler.shared.submit(.prints, maxAge: Self.maxAge, work: {
            completion(FeaturePrint.compute(buffer: buffer, rect: rect))
        }, dropped: dropped ?? { completion(nil) })
    }
}
