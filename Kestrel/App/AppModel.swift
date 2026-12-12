import Foundation
import CoreGraphics
import QuartzCore
import CoreImage
import CoreVideo

final class AppModel: ObservableObject {

    @Published var detections: [Detection] = []

    @Published var frameSize = CGSize(width: 1080, height: 1920)

    @Published var fps: Double = 0

    @Published var detectFPS: Double = 0

    @Published var inferenceMs: Double = 0

    @Published var cameraInfo: String = ""

    @Published var statusMessage: String?

    @Published var tracks: [Track] = []

    @Published var totals = SessionTotals()

    @Published var frameIndex: Int = 0

    @Published var pipelineMode: String = "DET --"

    @Published var plateStatus: String?

    @Published var rateNotice: String?

    @Published var trackerInfo = TrackerInfo()

    @Published var debugTracks: [Track] = []

    @Published var lock: TargetLockState?

    @Published var cameraSource = CameraSource(position: CameraPosition.stored, nightVision: false)

    let camera = CameraService()
    let context = ContextModel()
    let intel = IntelService()
    let pipeline = VisionPipeline()
    let recorder = ScreenRecorder()
    let nightVision = NightVisionModel()
    let ar = ARModel()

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
        nightVision.scan.onActiveChange = { [pipeline] active in
            pipeline.setScanActive(active)
        }
        nightVision.scan.onCameraRelease = { [camera] released in
            if released { camera.stop() } else { camera.resume() }
        }
        nightVision.scan.onCaptureLock = { [camera] locked in
            camera.setScanLock(locked)
        }
        camera.onDepth = { [nightVision] frame in
            nightVision.engine?.ingest(frame)
        }
        camera.onAmbientLight = { [nightVision, pipeline, weak self] value in
            pipeline.setSceneLight(value)
            DispatchQueue.main.async {
                nightVision.receiveAmbient(value)
                if let status = pipeline.nightStatus { self?.pipelineMode = status }
            }
        }
        camera.onSource = { [weak self] source in
            DispatchQueue.main.async { self?.applySource(source) }
        }
        camera.onFieldOfView = { [pipeline] degrees in
            pipeline.setFieldOfView(degrees)
        }
        camera.onFPS = { [weak self] value in
            DispatchQueue.main.async { self?.fps = value }
        }
        camera.onInfo = { [weak self] text in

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
        ar.controller.onFrame = { [pipeline, weak self] buffer, captureTime in
            self?.serviceSceneRequest(buffer)
            pipeline.process(buffer, captureTime: captureTime)
        }
        ar.controller.onFieldOfView = { [pipeline] degrees in
            pipeline.setFieldOfView(degrees)
        }
        ar.controller.onFPS = { [weak self] value in
            DispatchQueue.main.async { self?.fps = value }
        }
        ar.controller.onInfo = { [weak self] text in
            DispatchQueue.main.async { self?.cameraInfo = text }
        }
        ar.onActiveChange = { [weak self] active in
            self?.applyAR(active)
        }
        ar.onFailure = { [weak self] text in
            self?.statusMessage = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                if self?.statusMessage == text { self?.statusMessage = nil }
            }
        }
        context.start(camera: camera)
        camera.start()
        ar.start()
    }

    private func applyAR(_ active: Bool) {
        pipeline.setARMode(active)
        unlock()
        if active {
            camera.stop()
        } else {
            camera.resume()
        }
    }

    private func applySource(_ source: CameraSource) {
        let positionChanged = source.position != cameraSource.position
        let rearNightChanged = source.position == .back && source.nightVision != cameraSource.nightVision
        cameraSource = source
        nightVision.apply(source)
        pipeline.setSkipsVehicleJobs(source.position == .front || source.nightVision)
        pipeline.setNightVision(source.nightVision)
        if let status = pipeline.nightStatus { pipelineMode = status }
        if positionChanged || rearNightChanged { unlock() }
    }

    func pause() {
        camera.stop()
        ar.pause()
    }

    func resume() {
        guard started else { return }
        if ar.isActive {
            ar.resume()
        } else {
            camera.resume()
        }
    }

    private func handle(_ snapshot: PipelineSnapshot) {
        detections = snapshot.detections
        tracks = snapshot.tracks
        totals = snapshot.totals
        frameIndex = snapshot.frameIndex
        pipelineMode = snapshot.mode
        plateStatus = snapshot.plateStatus
        if rateNotice != snapshot.rateNotice { rateNotice = snapshot.rateNotice }
        trackerInfo = snapshot.tracker
        if !debugTracks.isEmpty || !snapshot.debugTracks.isEmpty { debugTracks = snapshot.debugTracks }
        frameSize = snapshot.frameSize
        inferenceMs = snapshot.inferenceMs
        if ar.isActive { ar.locator.update(tracks: snapshot.tracks) }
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

    func lockTrack(id: Int) {
        guard let t = tracks.first(where: { $0.id == id }) else { return }
        if t.category == .veh {
            intel.lock(trackID: t.displayID)
        } else {
            if intel.lockedTrackID != nil { intel.unlock() }
            pipeline.targetLock.start(rect: t.predictedRect(at: CACurrentMediaTime()), track: t, origin: .manual)
        }
    }

    func lockPoint(_ point: CGPoint) {
        if intel.lockedTrackID != nil { intel.unlock() }
        pipeline.targetLock.start(atFramePoint: point)
    }

    func lockRect(_ rect: CGRect) {
        if intel.lockedTrackID != nil { intel.unlock() }
        pipeline.targetLock.start(rect: rect, track: nil, origin: .manual)
    }

    func unlock() {
        pipeline.targetLock.unlock()
        intel.unlock()
    }

    private var identRequested: Set<Int> = []
    private var pulsedLockID = -1

    private func applyLock(_ state: TargetLockState?) {
        lock = state
        if let state, state.phase == .locked {
            if state.id != pulsedLockID {
                pulsedLockID = state.id
                ar.requestPulse()
            }
        } else if state == nil {
            pulsedLockID = -1
        }
        guard let state, state.phase == .locked, let crop = state.referenceCrop,
              !identRequested.contains(state.id), CACurrentMediaTime() - state.startedAt > 0.5,
              max(crop.width, crop.height) >= 48 else { return }

        if let category = state.category, category == .veh || category == .ped || category == .cyc { return }
        if intel.identifyTarget(lockID: state.id, crop: crop) { identRequested.insert(state.id) }
    }

    private let sceneLock = NSLock()
    private var sceneContext: CIContext { Imaging.context }

    private var sceneGrabs: [(CGImage?) -> Void] = []

    private var gallerySeen: [Int: Int] = [:]
    private var liveVehicleIDs: [Int: String] = [:]

    private func requestSceneFrame(_ deliver: @escaping (CGImage?) -> Void) {
        sceneLock.lock()
        sceneGrabs.append(deliver)
        sceneLock.unlock()
    }

    private func serviceSceneRequest(_ buffer: CVPixelBuffer) {
        sceneLock.lock()
        let grabs = sceneGrabs
        sceneGrabs = []
        sceneLock.unlock()
        guard !grabs.isEmpty else { return }
        grabs.forEach { $0(renderSceneFrame(buffer)) }
    }

    private func renderSceneFrame(_ buffer: CVPixelBuffer) -> CGImage? {
        let w = CGFloat(CVPixelBufferGetWidth(buffer))
        let h = CGFloat(CVPixelBufferGetHeight(buffer))
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, 768 / max(w, h))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return sceneContext.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: floor(w * scale), height: floor(h * scale)))
    }

    private var pausesVehicleIntel: Bool { cameraSource.position == .front || cameraSource.nightVision }

    private func feedIntel(_ snapshot: PipelineSnapshot) {
        let now = CACurrentMediaTime()

        var live: [Int: String] = [:]
        let gallery = pipeline.gallery
        for t in snapshot.tracks where t.category == .veh && !pausesVehicleIntel {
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

        guard !pausesVehicleIntel else { return }
        intel.sceneTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
        intel.hostTick(requestFrame: { [weak self] deliver in self?.requestSceneFrame(deliver) })
    }
}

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
