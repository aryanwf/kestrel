import Foundation
import CoreGraphics
import QuartzCore

/// Shared app state. All @Published values are mutated on the main thread only.
/// Detections flow: CameraService (frame queue) -> Detector (detector queue) -> main thread -> here.
final class AppModel: ObservableObject {
    /// Latest detections, normalized rects, top-left origin, relative to the upright camera frame.
    @Published var detections: [Detection] = []
    /// Size in pixels of the (upright) frame the detections refer to. Used for aspect-fill mapping.
    @Published var frameSize = CGSize(width: 1080, height: 1920)
    /// Camera frames per second delivered.
    @Published var fps: Double = 0
    /// Detector results per second.
    @Published var detectFPS: Double = 0
    /// Last inference time in milliseconds.
    @Published var inferenceMs: Double = 0
    /// Camera format summary such as "1080P60".
    @Published var cameraInfo: String = ""
    /// Non-nil when something blocks the pipeline (no model, no camera permission).
    @Published var statusMessage: String?

    let camera = CameraService()
    let detector = Detector()
    let context = ContextModel()
    let intel = IntelService()

    private var started = false
    private var detCount = 0
    private var detWindowStart = CACurrentMediaTime()

    func start() {
        guard !started else { return }
        started = true

        if let error = detector.loadError {
            statusMessage = error
        }

        camera.onFrame = { [detector] buffer in
            detector.process(buffer)
        }
        camera.onFPS = { [weak self] value in
            DispatchQueue.main.async { self?.fps = value }
        }
        camera.onInfo = { [weak self] text in
            DispatchQueue.main.async { self?.cameraInfo = text }
        }
        camera.onError = { [weak self] text in
            DispatchQueue.main.async { self?.statusMessage = text }
        }
        detector.onResult = { [weak self] result in
            DispatchQueue.main.async { self?.handle(result) }
        }
        context.start(camera: camera)
        camera.start()
    }

    private func handle(_ result: DetectionResult) {
        detections = result.detections
        frameSize = result.frameSize
        inferenceMs = result.inferenceMs

        detCount += 1
        let now = CACurrentMediaTime()
        if now - detWindowStart >= 1 {
            detectFPS = Double(detCount) / (now - detWindowStart)
            detCount = 0
            detWindowStart = now
        }
    }
}
