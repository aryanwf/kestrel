import Foundation
import CoreGraphics
import QuartzCore
import CoreImage
import CoreVideo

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

        pipeline.egoSpeed = { [context] in context.egoSpeedMps }
        camera.onFrame = { [pipeline, weak self] buffer in
            self?.storeFrame(buffer)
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
        feedIntel(snapshot)

        detCount += 1
        let now = CACurrentMediaTime()
        if now - detWindowStart >= 1 {
            detectFPS = Double(detCount) / (now - detWindowStart)
            detCount = 0
            detWindowStart = now
        }
    }

    // MARK: Intel feed

    private let frameLock = NSLock()
    private var latestBuffer: CVPixelBuffer?
    private lazy var sceneContext = CIContext()
    private var sentCrops: [Int: (version: Int, score: Float)] = [:]
    private var liveVehicleIDs: [Int: String] = [:]

    /// Camera queue. Keeps only the newest frame, for scene callouts.
    private func storeFrame(_ buffer: CVPixelBuffer) {
        frameLock.lock()
        latestBuffer = buffer
        frameLock.unlock()
    }

    /// Latest camera frame scaled to at most 768 px on the long side.
    private func sceneFrame() -> CGImage? {
        frameLock.lock()
        let buffer = latestBuffer
        frameLock.unlock()
        guard let buffer else { return nil }
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        let scale = min(1, 768 / max(w, h))
        let image = CIImage(cvPixelBuffer: buffer).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return sceneContext.createCGImage(image, from: CGRect(x: 0, y: 0, width: floor(w * scale), height: floor(h * scale)))
    }

    /// Main thread. Sends decent vehicle crops to the intel service and asks for scene callouts.
    private func feedIntel(_ snapshot: PipelineSnapshot) {
        let now = CACurrentMediaTime()

        var live: [Int: String] = [:]
        for t in snapshot.tracks where t.category == .veh {
            live[t.id] = t.displayID
            guard now - t.firstSeen > 0.5, let crop = t.bestCrop, let image = crop.image,
                  max(image.width, image.height) >= 96 else { continue }
            // Plates must be masked before anything leaves the device.
            guard t.plateChecks >= 2 else { continue }
            let sent = sentCrops[t.id]
            if let sent, crop.version <= sent.version { continue }
            let better = sent.map { crop.score >= $0.score * 1.5 } ?? false
            if intel.identifyVehicle(trackID: t.displayID, crop: image, betterView: better) {
                sentCrops[t.id] = (crop.version, crop.score)
            }
        }
        for (id, displayID) in liveVehicleIDs where live[id] == nil {
            intel.trackEnded(displayID)
        }
        liveVehicleIDs = live

        // Scene frames: black out every vehicle (tracked or not) so no plate can leak.
        intel.sceneTick(frame: { [weak self] in self?.sceneFrame() }, plateRects: sceneMaskRects(snapshot, now: now))
    }

    private func sceneMaskRects(_ snapshot: PipelineSnapshot, now: Double) -> [CGRect] {
        var rects: [CGRect] = []
        for t in snapshot.tracks where t.category == .veh {
            rects.append(t.predictedRect(at: now))
        }
        for d in snapshot.detections {
            switch d.label.lowercased() {
            case "car", "truck", "bus", "motorcycle", "train": rects.append(d.rect)
            default: break
            }
        }
        return rects.map { $0.insetBy(dx: -$0.width * 0.1, dy: -$0.height * 0.1) }
    }
}
