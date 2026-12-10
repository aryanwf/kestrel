import Foundation
import CoreGraphics

/// Camera motion between two frames, in normalized frame coordinates.
struct FrameMotion {
    var dt = 0.0
    var shift = 0.0
    var scale = 0.0
    var visualOK = false
    var isActive: Bool { false }

    func apply(to rect: CGRect) -> CGRect { rect }
}

/// Process-wide camera ego-motion, for drawing boxes that stay on their objects while the phone moves.
final class EgoMotion {
    static let shared = EgoMotion()

    func warp(_ rect: CGRect, from time: Double, elapsed: Double) -> CGRect { rect }
}
