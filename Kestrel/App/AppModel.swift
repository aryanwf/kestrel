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
    /// Camera format summary such as "1080P45".
    @Published var cameraInfo: String = ""
    /// Non-nil when something blocks the pipeline (no model, no camera permission).
    @Published var statusMessage: String?

    /// Confirmed tracks from the latest detection pass. Use `Track.predictedRect(at:)` to draw smoothly.
    @Published var tracks: [Track] = []
    /// Running session totals per category, plus unique plates.
    @Published var totals = SessionTotals()
    /// Camera frame counter at the time of the latest detection.
    @Published var frameIndex: Int = 0
    /// Detection mode, for example "DET 45HZ S" or "DET 30HZ S THERMAL".
    @Published var pipelineMode: String = "DET --"
    /// Non-nil when the plate model is missing or returns an unexpected format.
    @Published var plateStatus: String?
    /// Tracker counts and camera-motion readout (debug footer).
    @Published var trackerInfo = TrackerInfo()
    /// Tentative and lost tracks, only filled while Settings > tracker debug is on.
    @Published var debugTracks: [Track] = []

    /// The locked target, if any. Updated on lock changes and about 10 times a second while it moves. The HUD reads the
    /// live value from `pipeline.targetLock.snapshot()` for smooth drawing.
    @Published var lock: TargetLockState?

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
                let previous = self.modelError
                self.modelError = error
                if let error {
                    self.statusMessage = error
                } else if previous != nil, self.statusMessage == previous {
                    self.statusMessage = nil
                }
            }
        }
        DetectorBenchmark.shared.pipeline = pipeline
        pipeline.egoSpeed = { [context] in context.egoSpeedMps }
        pipeline.targetLock.onChange = { [weak self] state in
            DispatchQueue.main.async { self?.applyLock(state) }
        }
        intel.lockDriver = self
        camera.egoSpeed = { [context] in context.egoSpeedMps }
        camera.onFrame = { [pipeline, weak self] buffer in
            self?.serviceSceneRequest(buffer)
            pipeline.process(buffer, captureTime: self?.camera.lastCaptureTime ?? 0)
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
        trackerInfo = snapshot.tracker
        if !debugTracks.isEmpty || !snapshot.debugTracks.isEmpty { debugTracks = snapshot.debugTracks }
        frameSize = snapshot.frameSize
        inferenceMs = snapshot.inferenceMs
        feedIntel(snapshot)
        SessionLog.shared.record(snapshot.tracks, intel: { [intel] in intel.vehicles[$0] })

        detCount += 1
        let now = CACurrentMediaTime()
        if now - detWindowStart >= 1 {
            detectFPS = Double(detCount) / (now - detWindowStart)
            detCount = 0
            detWindowStart = now
        }
    }

    // MARK: Target lock

    /// Tap on a tracked box: lock that object.
    func lockTrack(id: Int) {
        guard let t = tracks.first(where: { $0.id == id }) else { return }
        if t.category == .veh {
            intel.lock(trackID: t.displayID)
        } else {
            if intel.lockedTrackID != nil { intel.unlock() }
            pipeline.targetLock.start(rect: t.predictedRect(at: CACurrentMediaTime()), track: t, origin: .manual)
        }
    }

    /// Tap on empty space (normalized frame point): lock the object under the finger.
    func lockPoint(_ point: CGPoint) {
        if intel.lockedTrackID != nil { intel.unlock() }
        pipeline.targetLock.start(atFramePoint: point)
    }

    /// Drag-to-draw: lock exactly this region (normalized frame rect).
    func lockRect(_ rect: CGRect) {
        if intel.lockedTrackID != nil { intel.unlock() }
        pipeline.targetLock.start(rect: rect, track: nil, origin: .manual)
    }

    func unlock() {
        pipeline.targetLock.unlock()
        intel.unlock()
    }

    private var identRequested: Set<Int> = []

    private func applyLock(_ state: TargetLockState?) {
        lock = state
        guard let state, state.phase == .locked, let crop = state.referenceCrop,
              !identRequested.contains(state.id), CACurrentMediaTime() - state.startedAt > 0.5,
              max(crop.width, crop.height) >= 48 else { return }
        // Vehicles are identified from their own best crop; people are never sent.
        if let category = state.category, category == .veh || category == .ped || category == .cyc { return }
        if intel.identifyTarget(lockID: state.id, crop: crop) { identRequested.insert(state.id) }
    }

    // MARK: Intel feed

    private let sceneLock = NSLock()
    private var sceneContext: CIContext { Imaging.context }
    /// Waiting for the next camera frame. Guarded by `sceneLock`.
    private var sceneGrabs: [(CGImage?) -> Void] = []
    /// Last gallery version handed to the intel service, by track id.
    private var gallerySeen: [Int: Int] = [:]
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
        sceneLock.unlock()
        guard !grabs.isEmpty else { return }
        grabs.forEach { $0(renderSceneFrame(buffer)) }
    }

    /// Camera frame scaled to at most 768 px on the long side.
    private func renderSceneFrame(_ buffer: CVPixelBuffer) -> CGImage? {
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(w, h))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return sceneContext.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: floor(w * scale), height: floor(h * scale)))
    }

    /// Main thread. Hands vehicle galleries to the intel service and asks for scene callouts.
    private func feedIntel(_ snapshot: PipelineSnapshot) {
        let now = CACurrentMediaTime()

        var live: [Int: String] = [:]
        let gallery = pipeline.gallery
        for t in snapshot.tracks where t.category == .veh {
            live[t.id] = t.displayID
            guard now - t.firstSeen > 0.4 else { continue }
            let version = gallery.version(of: t.id)
            guard version > 0, version != gallerySeen[t.id], let views = gallery.snapshot(of: t.id) else { continue }
            gallerySeen[t.id] = version
            intel.updateVehicle(trackID: t.displayID, gallery: views, colour: t.colour?.rawValue)
        }
        for (id, displayID) in liveVehicleIDs where live[id] == nil {
            intel.trackEnded(displayID)
            gallerySeen[id] = nil
        }
        liveVehicleIDs = live

        intel.sceneTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
        intel.hostTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
    }
}

// MARK: - Target lock driver

extension AppModel: TargetLockDriving {
    var hasActiveLock: Bool { pipeline.targetLock.isActive }

    @discardableResult
    func lockTrack(displayID: String, watchLabel: String?) -> Bool {
        guard let t = tracks.first(where: { $0.displayID == displayID }) else { return false }
        pipeline.targetLock.start(
            rect: t.predictedRect(at: CACurrentMediaTime()), track: t,
            origin: watchLabel == nil ? .manual : .watchlist, watchLabel: watchLabel
        )
        return true
    }

    func unlockTarget() {
        pipeline.targetLock.unlock()
    }
}
