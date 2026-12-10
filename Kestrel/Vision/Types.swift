import Foundation
import CoreGraphics

struct Detection: Identifiable, Equatable {
    let id: UUID
    /// Class name as stored in the model, for example "car".
    let label: String
    let confidence: Float
    /// Normalized (0...1) rect with a top-left origin, relative to the upright camera frame.
    let rect: CGRect
}

struct DetectionResult {
    let detections: [Detection]
    /// Pixel size of the upright frame the detections were made on.
    let frameSize: CGSize
    let inferenceMs: Double
}
