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
    let recorder = ScreenRecorder()

    private var started = false
    private var modelError: String?
    private var detCount = 0
    private var detWindowStart = CACurrentMediaTime()

    func start() {
        guard !started else { return }
        started = true

        pipeline.onLoadError = { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.modelError = error
                if let error {
                    self.statusMessage = error
                } else if self.statusMessage?.hasPrefix("MODEL") == true {
                    self.statusMessage = nil
                }
            }
        }
        pipeline.egoSpeed = { [context] in context.egoSpeedMps }
        camera.onFrame = { [pipeline, weak self] buffer in
            self?.serviceSceneRequest(buffer)
            pipeline.process(buffer)
        }
        camera.onFieldOfView = { [pipeline] degrees in
            pipeline.setFieldOfView(degrees)
        }
        camera.onFPS = { [weak self] value in
            DispatchQueue.main.async { self?.fps = value }
        }
        camera.onInfo = { [weak self] text in
            // Frames are flowing, so an earlier camera error (denied, interrupted) no longer applies.
            DispatchQueue.main.async {
                self?.cameraInfo = text
                self?.statusMessage = self?.modelError
            }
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

    /// App went to the background. iOS does not allow camera use there.
    func pause() {
        camera.stop()
    }

    /// App is active again.
    func resume() {
        guard started else { return }
        camera.resume()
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
        SessionLog.shared.record(snapshot.tracks, intelText: { [intel] in intel.vehicles[$0]?.display })

        detCount += 1
        let now = CACurrentMediaTime()
        if now - detWindowStart >= 1 {
            detectFPS = Double(detCount) / (now - detWindowStart)
            detCount = 0
            detWindowStart = now
        }
    }

    // MARK: Intel feed

    private let sceneLock = NSLock()
    private lazy var sceneContext = CIContext(options: [.cacheIntermediates: false])
    /// Waiting for the next camera frame. Guarded by `sceneLock`.
    private var sceneGrabs: [(CGImage?) -> Void] = []
    /// Recent vehicle and plate rects (normalized), newest last, at most 0.5 s old. Guarded by `sceneLock`.
    private var sceneHistory: [(t: Double, vehicles: [CGRect], plates: [CGRect])] = []
    private var sentCrops: [Int: (version: Int, score: Float)] = [:]
    private var liveVehicleIDs: [Int: String] = [:]

    /// Main thread. Remembers that the next camera frame should become a scene frame.
    private func requestSceneFrame(_ deliver: @escaping (CGImage?) -> Void) {
        sceneLock.lock()
        sceneGrabs.append(deliver)
        sceneLock.unlock()
    }

    /// Frame queue, every frame. A single lock check unless a scene frame was requested. The pixel buffer
    /// is used inside this call only.
    private func serviceSceneRequest(_ buffer: CVPixelBuffer) {
        sceneLock.lock()
        let grabs = sceneGrabs
        sceneGrabs = []
        let history = sceneHistory
        sceneLock.unlock()
        guard !grabs.isEmpty else { return }
        guard let masks = Self.sceneMasks(history, now: CACurrentMediaTime()) else {
            grabs.forEach { $0(nil) }
            return
        }
        let image = renderSceneFrame(buffer, masks: masks)
        grabs.forEach { $0(image) }
    }

    /// Camera frame scaled to at most 768 px on the long side, with `masks` blacked out.
    private func renderSceneFrame(_ buffer: CVPixelBuffer, masks: [CGRect]) -> CGImage? {
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        var image = CIImage(cvPixelBuffer: buffer)
        for m in masks {
            // Core Image uses a bottom-left origin.
            let r = CGRect(x: m.minX * w, y: (1 - m.maxY) * h, width: m.width * w, height: m.height * h)
                .integral.intersection(bounds)
            if r.isNull || r.isEmpty { continue }
            image = CIImage(color: .black).cropped(to: r).composited(over: image)
        }
        let scale = min(1, 768 / max(w, h))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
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

        // Scene frames: black out every vehicle and plate seen in the last 0.5 s.
        recordSceneRects(snapshot, now: now)
        intel.sceneTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
        intel.hostTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
    }

    /// Main thread, every snapshot.
    private func recordSceneRects(_ snapshot: PipelineSnapshot, now: Double) {
        var vehicles: [CGRect] = []
        var plates: [CGRect] = []
        for t in snapshot.tracks {
            if t.category == .veh { vehicles.append(t.predictedRect(at: now)) }
            plates.append(contentsOf: t.plateRects(at: now))
        }
        for d in snapshot.detections {
            let label = d.label.lowercased()
            switch label {
            case "car", "truck", "bus", "motorcycle", "train": vehicles.append(d.rect)
            default: if label.contains("plate") { plates.append(d.rect) }
            }
        }
        sceneLock.lock()
        if let last = sceneHistory.last, now - last.t < 0.04 {
            sceneHistory[sceneHistory.count - 1] = (now, vehicles, plates)
        } else {
            sceneHistory.append((now, vehicles, plates))
        }
        sceneHistory.removeAll { now - $0.t > 0.5 }
        sceneLock.unlock()
    }

    /// Rects to black out, or nil when the frame must not be sent (no recent detector result, or a
    /// recently seen vehicle would not be covered).
    private static func sceneMasks(_ history: [(t: Double, vehicles: [CGRect], plates: [CGRect])], now: Double) -> [CGRect]? {
        let recent = history.filter { now - $0.t <= 0.5 }
        // The detector has gone quiet, so we cannot know what is in view.
        guard let newest = recent.last, now - newest.t <= 0.5 else { return nil }

        let vehicles = recent.flatMap { $0.vehicles }
        let plates = recent.flatMap { $0.plates }
        var masks = vehicles.map { $0.insetBy(dx: -$0.width * 0.1, dy: -$0.height * 0.1) }
        masks += plates.map { $0.insetBy(dx: -$0.width * 0.5, dy: -$0.height * 0.5) }
        masks = merged(masks)

        for v in vehicles where !masks.contains(where: { $0.insetBy(dx: -0.0005, dy: -0.0005).contains(v) }) {
            return nil
        }
        return masks
    }

    /// Unions overlapping rects so the mask list stays short.
    private static func merged(_ rects: [CGRect]) -> [CGRect] {
        var out = rects
        var changed = true
        while changed && out.count > 1 {
            changed = false
            var i = 0
            while i < out.count {
                var j = i + 1
                while j < out.count {
                    if out[i].intersects(out[j]) {
                        out[i] = out[i].union(out[j])
                        out.remove(at: j)
                        changed = true
                    } else {
                        j += 1
                    }
                }
                i += 1
            }
        }
        return out
    }
}