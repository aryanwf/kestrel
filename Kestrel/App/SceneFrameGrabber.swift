import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import os

typealias SceneFrameDelivery = @Sendable (CGImage?) -> Void

final class SceneFrameGrabber: FrameTapping, Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: [SceneFrameDelivery]())

    func request(_ deliver: @escaping SceneFrameDelivery) {
        pending.withLock { $0.append(deliver) }
    }

    func tap(_ buffer: CVPixelBuffer) {
        let grabs = pending.withLock { waiting in
            defer { waiting = [] }
            return waiting
        }
        guard !grabs.isEmpty else { return }
        grabs.forEach { $0(render(buffer)) }
    }

    private func render(_ buffer: CVPixelBuffer) -> CGImage? {
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(w, h))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return Imaging.context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: floor(w * scale), height: floor(h * scale)))
    }
}
