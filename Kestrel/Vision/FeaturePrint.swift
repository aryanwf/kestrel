import Foundation
import CoreVideo
import Vision

enum FeaturePrint {

    static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
        var d: Float = 0
        do {
            try a.computeDistance(&d, to: b)
        } catch {
            return nil
        }
        return d
    }

    static func compute(buffer: CVPixelBuffer, rect: CGRect) -> VNFeaturePrintObservation? {
        let padded = rect.insetBy(dx: -rect.width * 0.08, dy: -rect.height * 0.08)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard padded.width > 0.01, padded.height > 0.01 else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill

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

final class FeaturePrintService {
    static let shared = FeaturePrintService()

    private static let maxAge = 0.4

    @discardableResult
    func submit(buffer: CVPixelBuffer, rect: CGRect, dropped: (() -> Void)? = nil,
                completion: @escaping (VNFeaturePrintObservation?) -> Void) -> Bool {
        ANEScheduler.shared.submit(.prints, maxAge: Self.maxAge, work: {
            completion(FeaturePrint.compute(buffer: buffer, rect: rect))
        }, dropped: dropped ?? { completion(nil) })
    }
}
