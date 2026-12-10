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

    /// Confirmed tracks from the latest detection pass. Use `Track.predictedRect(at:)` to draw smoothly.
    @Published var tracks: [Track] = []
    /// Running session totals per category, plus unique plates.
    @Published var totals = SessionTotals()
    /// Camera frame counter at the time of the latest detection.
    @Published var frameIndex: Int = 0
    /// Detection mode, for example "DET 60HZ" or "DET 30HZ THERMAL".
    @Published var pipelineMode: String = "DET 60HZ"
    /// Non-nil when the plate model is missing or returns an unexpected format.
    @Published var plateStatus: String?

    let camera = CameraService()
    let context = ContextModel()
    let intel = IntelService()
    let pipeline = VisionPipeline()

    private var started = false
    private var detCount = 0
    private var detWindowStart = CACurrentMediaTime()

    func start() {
        guard !started else { return }
        started = true

        if let error = pipeline.loadError {
            statusMessage = error
        }

        camera.onFrame = { [pipeline] buffer in
            pipeline.process(buffer)
        }
        camera.onFieldOfView = { [pipeline] degrees in
            pipeline.setFieldOfView(degrees)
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
        pipeline.onSnapshot = { [weak self] snapshot in
            DispatchQueue.main.async { self?.handle(snapshot) }
        }
        context.start(camera: camera)
        camera.start()
    }

    private func handle(_ snapshot: PipelineSnapshot) {
        detections = snapshot.detections
        tracks = snapshot.tracks
        totals = snapshot.totals
        frameIndex = snapshot.frameIndex
        pipelineMode = snapshot.mode
        plateStatus = snapshot.plateStatus
        frameSize = snapshot.frameSize
        inferenceMs = snapshot.inferenceMs

        detCount += 1
        let now = CACurrentMediaTime()
        if now - detWindowStart >= 1 {
            detectFPS = Double(detCount) / (now - detWindowStart)
            detCount = 0
            detWindowStart = now
        }
    }
}
